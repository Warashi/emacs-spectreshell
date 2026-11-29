;;; spectreshell-eshell-test.el --- ERT integration tests for spectreshell-eshell.el -*- lexical-binding: t; -*-

;; Phase 5 (spectreshell-eshell.el) の完了条件である「ERT 統合テストが
;; 通る」を満たすテスト。`emacs -batch' から実際に eshell バッファで
;; 外部プロセス (printf/sleep/false/cat) を走らせ、
;; `spectreshell-eshell-mode' がプロセスの出力を spectreshell 経由で
;; 描画し、semi-char モードの出入りとプロンプトへの復帰を正しく行う
;; ことを検証する。batch モードにも選択ウィンドウはあるため、
;; `spectreshell-eshell--terminal-size' はフォールバックではなく
;; ウィンドウ計測の経路を通り、23 行 79 桁になる。

(require 'ert)
(require 'cl-lib)
(require 'eshell)
(require 'spectreshell-test-helper)
(require 'spectreshell)
(require 'spectreshell-eshell)

;; ---------------------------------------------------------------------
;; テストヘルパー
;; ---------------------------------------------------------------------

(defconst spectreshell-eshell-test--timeout 10
  "このファイルの待機ヘルパーが1回のポーリングでブロックしてよい上限秒数。
CI での flaky さを避けるため、無限ループにはせずここで確実に諦める。")

(defun spectreshell-eshell-test--wait-until (predicate)
  "PREDICATE (引数なし関数) が non-nil を返すまでポーリングして待つ。
`accept-process-output' で待ちつつ、
`spectreshell-eshell-test--timeout' 秒を過ぎたら諦める。戻り値は
PREDICATE の最終的な値なので、呼び出し側はこれを `should' に渡せば
タイムアウトをテスト失敗として検出できる。"
  (let ((deadline (time-add (current-time) spectreshell-eshell-test--timeout)))
    (while (and (not (funcall predicate))
                (time-less-p (current-time) deadline))
      (accept-process-output nil 0.05))
    (funcall predicate)))

(defun spectreshell-eshell-test--wait-for-command (buffer)
  "BUFFER で現在実行中の eshell コマンドが終わるまで待つ。"
  (spectreshell-eshell-test--wait-until
   (lambda () (with-current-buffer buffer (null (eshell-tail-process))))))

(defun spectreshell-eshell-test--kill-buffer (buffer)
  "BUFFER (とそこに残っている可能性のあるプロセス) を問い合わせなしで消す。"
  (when (buffer-live-p buffer)
    (let ((kill-buffer-query-functions nil)
          (eshell-kill-processes-on-exit t))
      (kill-buffer buffer))))

(defmacro spectreshell-eshell-test--with-eshell (buffer-var &rest body)
  "`spectreshell-eshell-mode' を有効にした新規 eshell バッファで BODY を実行する.
BUFFER-VAR にそのバッファを束縛する。BODY の前後で `spectreshell-eshell-mode'
のグローバル状態を元に戻し、バッファ (と残っていれば中のプロセス) は
BODY がエラーで抜けても確実に kill する。"
  (declare (indent 1))
  (let ((was-on (gensym "spectreshell-eshell-test-was-on")))
    `(let ((,was-on spectreshell-eshell-mode))
       (unwind-protect
           (progn
             (spectreshell-eshell-mode 1)
             (let ((,buffer-var (eshell t)))
               (unwind-protect
                   (progn ,@body)
                 (spectreshell-eshell-test--kill-buffer ,buffer-var))))
         (spectreshell-eshell-mode (if ,was-on 1 -1))))))

(defun spectreshell-eshell-test--send (buffer input)
  "BUFFER の末尾に INPUT を挿入し、コマンドとして送信する。"
  (with-current-buffer buffer
    (goto-char (point-max))
    (insert input)
    (eshell-send-input)))

(defun spectreshell-eshell-test--prompt-shown-p (buffer)
  "BUFFER が現在末尾にプロンプトを表示していれば non-nil を返す。
`em-prompt.el' の `eshell-emit-prompt' はプロンプト文字列全体に
`field' プロパティ `prompt' を付けるので、その有無で判定できる。"
  (with-current-buffer buffer
    (and (> (point-max) (point-min))
         (eq (get-text-property (1- (point-max)) 'field) 'prompt))))

;; ---------------------------------------------------------------------
;; 色付き出力 + プロンプト復帰
;; ---------------------------------------------------------------------

(ert-deftest spectreshell-eshell-test-colored-output-renders-and-prompt-returns ()
  "SGR 付き printf 出力が face 付きで描画され、コマンド後にプロンプトへ戻る。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "printf 'A\\033[31mB\\033[0m\\n'")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (should (spectreshell-eshell-test--wait-until
             (lambda () (spectreshell-eshell-test--prompt-shown-p buf))))
    (with-current-buffer buf
      (save-excursion
        (goto-char (point-min))
        ;; 大文字小文字を区別しないと、プロンプトに出るディレクトリ名に
        ;; "ab" が含まれるだけで先にそちらへ一致してしまう。
        (let ((case-fold-search nil))
          (should (search-forward "AB" nil t)))
        ;; "B" (見つけた位置の直前の文字) に色付きの face が乗っている。
        (should (get-text-property (1- (point)) 'face))))))

;; ---------------------------------------------------------------------
;; rows を超える出力のスクロールアウト確定化
;; ---------------------------------------------------------------------

(ert-deftest spectreshell-eshell-test-output-past-rows-is-fully-committed ()
  "端末の rows (batch では 23) を超える行数を出しても、全行バッファに残る。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send
     buf (format "printf '%%d\\n' %s"
                  (mapconcat #'number-to-string (number-sequence 1 40) " ")))
    (should (spectreshell-eshell-test--wait-for-command buf))
    (with-current-buffer buf
      (let ((lines (mapcar #'string-trim-right (split-string (buffer-string) "\n"))))
        (dolist (n (number-sequence 1 40))
          (should (member (number-to-string n) lines)))))))

;; ---------------------------------------------------------------------
;; パイプ最終段の改行 (ONLCR)
;; ---------------------------------------------------------------------

(ert-deftest spectreshell-eshell-test-piped-output-lines-start-at-column-zero ()
  "パイプの最終段でも各行が左端から始まる (階段状にならない)。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "printf 'a\\nb\\nc\\n' | cat")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (with-current-buffer buf
      (should-not (string-search "/dev/tty" (buffer-string)))
      (let ((lines (mapcar #'string-trim-right (split-string (buffer-string) "\n"))))
        (dolist (text '("a" "b" "c"))
          (should (member text lines)))))))

;; ---------------------------------------------------------------------
;; パイプ最終段の helper (issues.org の M-17)
;; ---------------------------------------------------------------------

(defun spectreshell-eshell-test--lines (buffer)
  "BUFFER の各行を、行末の空白を落として返す。"
  (with-current-buffer buffer
    (mapcar #'string-trim-right (split-string (buffer-string) "\n"))))

(ert-deftest spectreshell-eshell-test-pipe-helper-is-found ()
  "ビルド済みのチェックアウトでは helper が自動で見つかる。
見つからないと以下の helper 経路のテストは従来の経路を通って緑に
なりうるので、前提として確かめる。"
  (should spectreshell-eshell-pipe-helper)
  (should (file-executable-p spectreshell-eshell-pipe-helper)))

(ert-deftest spectreshell-eshell-test-pipe-stage-runs-under-helper ()
  "パイプ最終段は helper の下で、非パイプのコマンドは従来どおり動く。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "seq 1 2 | sleep 30")
    (let ((proc (spectreshell-eshell-test--wait-for-foreground buf)))
      (should (equal (car (process-command proc)) spectreshell-eshell-pipe-helper))
      (should (eq (process-type proc) 'real))
      (should-not (process-tty-name proc 'stdout))
      (kill-process proc)
      (should (spectreshell-eshell-test--wait-for-command buf)))
    (spectreshell-eshell-test--send buf "sleep 30")
    (let ((proc (spectreshell-eshell-test--wait-for-foreground buf)))
      (should (equal (car (process-command proc)) "/bin/sh"))
      (kill-process proc)
      (should (spectreshell-eshell-test--wait-for-command buf)))))

(ert-deftest spectreshell-eshell-test-pipe-stage-falls-back-without-helper ()
  "helper が無ければ、パイプ最終段は従来の経路で出力を描く。"
  (let ((spectreshell-eshell-pipe-helper nil))
    (spectreshell-eshell-test--with-eshell buf
      (spectreshell-eshell-test--send buf "printf 'a\\nb\\n' | cat")
      (should (spectreshell-eshell-test--wait-for-command buf))
      (let ((lines (spectreshell-eshell-test--lines buf)))
        (should (member "a" lines))
        (should (member "b" lines))))))

(ert-deftest spectreshell-eshell-test-pipe-stage-pty-is-sane ()
  "helper の pty は erase が DEL で、エコーと ONLCR が効いている。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "seq 1 2 | sh -c 'stty -a </dev/tty'")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (with-current-buffer buf
      (should (string-search "erase = ^?" (buffer-string)))
      (should (string-match-p "[ \n]onlcr[ \n]" (buffer-string)))
      (should (string-match-p "[ \n]echo[ \n]" (buffer-string))))))

(ert-deftest spectreshell-eshell-test-pipe-stage-stderr-goes-through-pty ()
  "パイプ最終段の stderr も pty を通り、各行が左端から始まる。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "seq 1 2 | sh -c 'echo E1 >&2; echo E2 >&2'")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (let ((lines (spectreshell-eshell-test--lines buf)))
      (should (member "E1" lines))
      (should (member "E2" lines)))))

(ert-deftest spectreshell-eshell-test-pipe-stage-keeps-redirected-stderr ()
  "eshell が stderr を別の先へ向けたパイプ最終段では、stderr は pty を通らない。
helper は自分の stdout と stderr が別の実体なら、子に stderr をそのまま
継がせる。pty に向けてしまうと /dev/null へ捨てたはずの ERR が画面に出る。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send
     buf "seq 1 2 | sh -c 'echo OUT; echo ERR >&2' 2> /dev/null")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (let ((lines (spectreshell-eshell-test--lines buf)))
      (should (member "OUT" lines))
      (should-not (member "ERR" lines)))))

(ert-deftest spectreshell-eshell-test-pipe-stage-follows-window-size ()
  "パイプ最終段の子にも、端末のサイズの変更が pty のサイズとして届く。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send
     buf "seq 1 2 | sh -c 'echo READY; read -r x </dev/tty; stty size </dev/tty'")
    (let ((proc (spectreshell-eshell-test--wait-for-foreground buf)))
      (should (spectreshell-eshell-test--wait-until
               (lambda () (member "READY" (spectreshell-eshell-test--lines buf)))))
      (spectreshell-eshell--set-window-size proc 17 61)
      (with-current-buffer buf
        (funcall (spectreshell-send-fn spectreshell--current) "\r"))
      (should (spectreshell-eshell-test--wait-for-command buf))
      (should (member "17 61" (spectreshell-eshell-test--lines buf))))))

(ert-deftest spectreshell-eshell-test-pipe-stage-cleans-up-socket ()
  "パイプ最終段が終わると、socket のファイルも接続も残らない。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "seq 1 2 | cat")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (should (spectreshell-eshell-test--wait-until
             (lambda ()
               (not (seq-some (lambda (proc)
                                (string-prefix-p "spectreshell-pipe-helper-socket"
                                                 (process-name proc)))
                              (process-list))))))
    (should (null (directory-files spectreshell-eshell--socket-directory
                                   nil directory-files-no-dot-files-regexp)))))

(ert-deftest spectreshell-eshell-test-channel-sends-queued-frames-on-connect ()
  "helper が繋ぐ前に送ったフレームは、繋いだときに送った順で届く。"
  (let* ((channel (spectreshell-eshell--channel-open))
         (received "")
         (client nil))
    (should channel)
    (unwind-protect
        (progn
          (spectreshell-eshell--channel-send channel "one")
          (spectreshell-eshell--channel-send channel "two")
          (setq client (make-network-process
                        :name "spectreshell-test-helper-client"
                        :family 'local
                        :service (spectreshell-eshell--channel-path channel)
                        :coding 'no-conversion
                        :noquery t
                        :filter (lambda (_proc bytes)
                                  (setq received (concat received bytes)))))
          (should (spectreshell-eshell-test--wait-until
                   (lambda () (equal received "onetwo"))))
          (spectreshell-eshell--channel-send channel "three")
          (should (spectreshell-eshell-test--wait-until
                   (lambda () (equal received "onetwothree"))))
          ;; 繋いだ時点で listen をやめ、socket のファイルも消す。
          (should-not (file-exists-p (spectreshell-eshell--channel-path channel))))
      (spectreshell-eshell--channel-close channel)
      (when client (delete-process client)))))

(ert-deftest spectreshell-eshell-test-channel-drops-frames-after-helper-left ()
  "helper が切った後に送ったフレームは、エラーにせず捨てる。
短いコマンドでは、Emacs が接続の終わりに気付く前に helper が終わり、
その後のキー入力や端末応答の送信が失敗する。実際に切らせると、SIGPIPE
を無視しない batch の Emacs はエラーではなくシグナルで死ぬ
\(sysdep.c) ので、送信の失敗を差し込む。"
  (let* ((channel (spectreshell-eshell--channel-open))
         (client (make-network-process
                  :name "spectreshell-test-helper-client"
                  :family 'local
                  :service (spectreshell-eshell--channel-path channel)
                  :noquery t)))
    (unwind-protect
        (progn
          (should (spectreshell-eshell-test--wait-until
                   (lambda () (spectreshell-eshell--channel-client channel))))
          (cl-letf (((symbol-function 'process-send-string)
                     (lambda (proc _string)
                       (error "Process %s no longer connected to pipe; closed it"
                              (process-name proc)))))
            (spectreshell-eshell--channel-send channel "x")
            (spectreshell-eshell--channel-send channel "y")))
      (spectreshell-eshell--channel-close channel)
      (delete-process client))))

(ert-deftest spectreshell-eshell-test-frames-encode-length-and-size ()
  "フレームは種別、big endian の長さかサイズ、中身の順に並ぶ。"
  (should (equal (spectreshell-eshell--frame-data "hi") "D\0\0\0\2hi"))
  (should (equal (spectreshell-eshell--frame-data (make-string 300 ?x))
                 (concat "D\0\0\1\54" (make-string 300 ?x))))
  (should (equal (spectreshell-eshell--frame-resize 24 300) "W\0\30\1\54")))

;; ---------------------------------------------------------------------
;; semi-char モードの出入り
;; ---------------------------------------------------------------------

(ert-deftest spectreshell-eshell-test-semi-char-mode-during-then-off-after ()
  "実行中は semi-char モードに入り、終了後には抜けている。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "sleep 0.3")
    (should (spectreshell-eshell-test--wait-until
             (lambda () (with-current-buffer buf spectreshell-semi-char-mode))))
    (should (spectreshell-eshell-test--wait-for-command buf))
    (with-current-buffer buf
      (should-not spectreshell-semi-char-mode))))

;; ---------------------------------------------------------------------
;; 非0終了コード
;; ---------------------------------------------------------------------

(ert-deftest spectreshell-eshell-test-nonzero-exit-still-recovers ()
  "非0終了のコマンドでも semi-char を抜けて通常のプロンプトに戻る。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "false")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (should (spectreshell-eshell-test--wait-until
             (lambda () (spectreshell-eshell-test--prompt-shown-p buf))))
    (with-current-buffer buf
      (should-not spectreshell-semi-char-mode)
      (should (= eshell-last-command-status 1)))))

;; ---------------------------------------------------------------------
;; sentinel の堅牢性
;; ---------------------------------------------------------------------

(ert-deftest spectreshell-eshell-test-detach-error-does-not-block-eshell-sentinel ()
  "detach が signal しても eshell-sentinel は必ず実行される。
実行されないと eshell-process-list からプロセスが消えず、eshell は
コマンド実行中のまま次のプロンプトを出せなくなる。batch モードでは
sentinel 内で escape したエラーが Emacs ごと落とすため、実プロセスは
使わず sentinel 関数を直接呼んで検証する。"
  (let ((sentinel-ran nil))
    (cl-letf (((symbol-function 'spectreshell-eshell--detach)
               (lambda (_proc)
                 (error "spectreshell-eshell-test: injected detach failure")))
              ((symbol-function 'eshell-sentinel)
               (lambda (_proc _string) (setq sentinel-ran t)))
              ((symbol-function 'process-live-p) (lambda (_proc) nil)))
      (should-error (spectreshell-eshell--sentinel 'fake-proc "finished\n"))
      (should sentinel-ran))))

(ert-deftest spectreshell-eshell-test-filter-ignores-detached-process ()
  "detach 後 (端末プロパティが nil) に届いた残余出力で filter が
エラーにならない。"
  (let* ((buf (generate-new-buffer " *spectreshell-filter-test*"))
         (proc (make-process :name "spectreshell-test-cat"
                             :command '("cat")
                             :buffer buf
                             :connection-type 'pipe)))
    (unwind-protect
        (progn
          (spectreshell-eshell--filter proc "leftover bytes")
          ;; 端末プロパティなしでは何も描画されない (エラーにもならない)。
          (should (= (buffer-size buf) 0)))
      (delete-process proc)
      (kill-buffer buf))))

;; ---------------------------------------------------------------------
;; キー送信経路の統合確認 (process-send-string 経由のエコー)
;; ---------------------------------------------------------------------

(ert-deftest spectreshell-eshell-test-typed-input-echoes-through-pty ()
  "*cat への process-send-string 入力が PTY エコー経由で描画される。
`*' プレフィックスで `eshell/cat' (Lisp 実装) をバイパスし、実プロセス
としての外部 cat を強制する (docs/design.org のキー送信経路は
`spectreshell-send-key'/`spectreshell-yank' が担うが、それらが最終的に
呼ぶ `process-send-string' 自体がここで検証したい統合経路)。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "*cat")
    (should (spectreshell-eshell-test--wait-until
             (lambda () (with-current-buffer buf
                          (and spectreshell-eshell--process
                               (process-live-p spectreshell-eshell--process))))))
    (process-send-string (with-current-buffer buf spectreshell-eshell--process) "hello\n")
    (should (spectreshell-eshell-test--wait-until
             (lambda () (with-current-buffer buf
                          (string-match-p "hello" (buffer-string))))))
    (process-send-string (with-current-buffer buf spectreshell-eshell--process) "\C-d")
    (should (spectreshell-eshell-test--wait-for-command buf))))

;; ---------------------------------------------------------------------
;; emacs モード中の RET (eshell-send-input)
;; ---------------------------------------------------------------------

(defun spectreshell-eshell-test--wait-for-foreground (buffer)
  "BUFFER で前景ジョブが attach されるまで待ち、そのプロセスを返す。"
  (spectreshell-eshell-test--wait-until
   (lambda () (let ((proc (buffer-local-value 'spectreshell-eshell--process buffer)))
                (and proc (process-live-p proc) proc)))))

(ert-deftest spectreshell-eshell-test-emacs-mode-input-is-not-inserted ()
  "emacs モードで打った行はプロセスへ届き、バッファには二重に残らない。
eshell 自身の挿入が残ると、pty のエコーとプログラムの出力に加えて
同じ行が 3 個目として並び、しかも領域の外に入るので時系列が崩れる。
pty のエコーは `stty -echo' で止めてあるので、ZZTOP が 2 個見えたら
それは eshell の挿入である。attach 直後ではなく READY を待ってから
打つのは、`stty' が走るより前に届いた入力にはまだエコーが効くため。
待つのは行頭の READY に限る。コマンドライン自体にも READY の文字が
あり、そちらで待機が抜けると子が `stty' を走らせる前に入力が届いて
エコーが残る。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send
     buf "*sh -c 'stty -echo; echo READY; read -r x; echo GOT=$x'")
    (should (spectreshell-eshell-test--wait-for-foreground buf))
    (should (spectreshell-eshell-test--wait-until
             (lambda () (with-current-buffer buf
                          (string-match-p "^READY" (buffer-string))))))
    (with-current-buffer buf
      (spectreshell-semi-char-mode -1)
      (goto-char (point-max))
      (insert "ZZTOP")
      (eshell-send-input))
    (should (spectreshell-eshell-test--wait-until
             (lambda () (with-current-buffer buf
                          (string-match-p "GOT=ZZTOP" (buffer-string))))))
    (should (spectreshell-eshell-test--wait-for-command buf))
    (with-current-buffer buf
      (should (= 1 (cl-count "ZZTOP" (split-string (buffer-string) "\n")
                             :test (lambda (needle line) (string-search needle line))))))))

(ert-deftest spectreshell-eshell-test-emacs-mode-empty-input-adds-no-line ()
  "emacs モードでの空の RET はバッファに行を足さない。
入力を読まないプロセスの実行中でも RET は押せてしまうので、押した分だけ
端末領域の外に空行が積まれてはいけない。エコーが有効なままだと RET が
領域内に改行として現れる (semi-char モードの RET と同じ) ので、
`stty -echo' が済んだ印である READY を待ってから押す。コマンドラインの
READY で待機が抜けないよう、行頭の READY に限る。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send
     buf "*sh -c 'stty -echo; echo READY; sleep 30'")
    (let ((proc (spectreshell-eshell-test--wait-for-foreground buf)))
      (should proc)
      (should (spectreshell-eshell-test--wait-until
               (lambda () (with-current-buffer buf
                            (string-match-p "^READY" (buffer-string))))))
      (with-current-buffer buf
        (spectreshell-semi-char-mode -1)
        (goto-char (point-max))
        (let ((before (buffer-string)))
          (eshell-send-input)
          (eshell-send-input)
          (should (equal before (buffer-string)))))
      (kill-process proc)
      (should (spectreshell-eshell-test--wait-for-command buf)))))

;; ---------------------------------------------------------------------
;; semi-char モードの C-c C-c
;; ---------------------------------------------------------------------

(defun spectreshell-eshell-test--type (buffer keys)
  "BUFFER を選択ウィンドウに出して KEYS (`kbd' 形式) を打つ。"
  (save-window-excursion
    (switch-to-buffer buffer)
    (execute-kbd-macro (kbd keys))))

(ert-deftest spectreshell-eshell-test-c-c-c-c-sends-c-c-to-raw-child ()
  "C-c C-c は SIGINT ではなく C-c を子へ送り、raw モードの子は 0x03 を読む。
Claude Code などは raw モードで C-c を自分で解釈し、2 回押しで終了する。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send
     buf "*sh -c 'stty raw -echo; echo READY; od -An -tx1 -N1'")
    (should (spectreshell-eshell-test--wait-for-foreground buf))
    (should (spectreshell-eshell-test--wait-until
             (lambda () (with-current-buffer buf
                          (string-match-p "^READY" (buffer-string))))))
    (spectreshell-eshell-test--type buf "C-c C-c")
    (should (spectreshell-eshell-test--wait-until
             (lambda () (with-current-buffer buf
                          (string-match-p "^ *03$" (buffer-string))))))
    (should (spectreshell-eshell-test--wait-for-command buf))))

(ert-deftest spectreshell-eshell-test-c-c-c-c-interrupts-cooked-child ()
  "C-c C-c で、ISIG が有効な子は tty ドライバの SIGINT で終わる。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "sleep 30")
    (should (spectreshell-eshell-test--wait-for-foreground buf))
    (spectreshell-eshell-test--type buf "C-c C-c")
    (should (spectreshell-eshell-test--wait-for-command buf))))

;; ---------------------------------------------------------------------
;; 異常系: シグナル死・実行中のバッファ kill
;; ---------------------------------------------------------------------

(ert-deftest spectreshell-eshell-test-killed-process-recovers-prompt ()
  "kill-process によるシグナル死でも semi-char を抜けてプロンプトに戻る。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "sleep 30")
    (should (spectreshell-eshell-test--wait-until
             (lambda () (with-current-buffer buf
                          (and spectreshell-eshell--process
                               (process-live-p spectreshell-eshell--process))))))
    (kill-process (with-current-buffer buf spectreshell-eshell--process))
    (should (spectreshell-eshell-test--wait-for-command buf))
    (should (spectreshell-eshell-test--wait-until
             (lambda () (spectreshell-eshell-test--prompt-shown-p buf))))
    (with-current-buffer buf
      (should-not spectreshell-semi-char-mode)
      (should (null spectreshell--current)))))

(ert-deftest spectreshell-eshell-test-kill-buffer-during-command-releases-terminal ()
  "プロセス実行中にバッファを kill しても端末オブジェクトが解放される
(detach の「バッファ亡き後は直接 release」分岐)。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "sleep 30")
    (should (spectreshell-eshell-test--wait-until
             (lambda () (with-current-buffer buf
                          (and spectreshell-eshell--process
                               (process-live-p spectreshell-eshell--process))))))
    (let* ((proc (with-current-buffer buf spectreshell-eshell--process))
           (obj (process-get proc 'spectreshell-eshell-terminal)))
      (spectreshell-eshell-test--kill-buffer buf)
      ;; sentinel が走って detach が終わる (プロパティが消える) まで待つ。
      (should (spectreshell-eshell-test--wait-until
               (lambda () (null (process-get proc 'spectreshell-eshell-terminal)))))
      ;; モジュール端末は release 済みであるべき。
      (should-error (spectreshell--feed (spectreshell-term obj) "x")
                    :type 'spectreshell-terminal-released))))

;; ---------------------------------------------------------------------
;; 複数端末の同時利用
;; ---------------------------------------------------------------------

(ert-deftest spectreshell-eshell-test-two-eshell-buffers-run-independently ()
  "eshell バッファ 2 つで並行に実行しても端末が混線しない
(spectreshell--current のバッファローカル分離)。"
  (spectreshell-eshell-test--with-eshell buf1
    (let ((buf2 (eshell t)))
      (unwind-protect
          (progn
            (spectreshell-eshell-test--send buf1 "*cat")
            (spectreshell-eshell-test--send buf2 "*cat")
            (dolist (buf (list buf1 buf2))
              (should (spectreshell-eshell-test--wait-until
                       (lambda () (with-current-buffer buf
                                    (and spectreshell-eshell--process
                                         (process-live-p spectreshell-eshell--process)))))))
            ;; 2 バッファは別々の端末オブジェクトを持つ。
            (should-not (eq (buffer-local-value 'spectreshell--current buf1)
                            (buffer-local-value 'spectreshell--current buf2)))
            ;; それぞれの入力エコーが自分のバッファにだけ現れる。
            (process-send-string
             (buffer-local-value 'spectreshell-eshell--process buf1) "first\n")
            (process-send-string
             (buffer-local-value 'spectreshell-eshell--process buf2) "second\n")
            (should (spectreshell-eshell-test--wait-until
                     (lambda () (with-current-buffer buf1
                                  (string-match-p "first" (buffer-string))))))
            (should (spectreshell-eshell-test--wait-until
                     (lambda () (with-current-buffer buf2
                                  (string-match-p "second" (buffer-string))))))
            (with-current-buffer buf1
              (should-not (string-match-p "second" (buffer-string))))
            (with-current-buffer buf2
              (should-not (string-match-p "first" (buffer-string))))
            (dolist (buf (list buf1 buf2))
              (process-send-string
               (buffer-local-value 'spectreshell-eshell--process buf) "\C-d")
              (should (spectreshell-eshell-test--wait-for-command buf))))
        (spectreshell-eshell-test--kill-buffer buf2)))))

;; ---------------------------------------------------------------------
;; em-term.el の visual-command 迂回のバイパス
;; ---------------------------------------------------------------------

(ert-deftest spectreshell-eshell-test-visual-command-stays-in-eshell-buffer ()
  "less (eshell-visual-commands) が別 term バッファへ逃げず eshell 内で動く。
`em-term.el' はデフォルトで `less' を `eshell-exec-visual' へ回して
専用の `term-mode' バッファに逃がすが、それでは spectreshell が全く
関与できない (docs/design.org の \"visual command の別バッファ逃がしは
不要になる\" という決定の裏付け)。"
  (spectreshell-eshell-test--with-eshell buf
    (let ((buffer-count-before (length (buffer-list))))
      ;; Emacs プロセスの CWD に依存しないよう、リポジトリルート基準の
      ;; 絶対パスで less に渡す。ASCII だけのファイルにするのは、C ロケール
      ;; (nix の sandbox) の less が非 ASCII を含むファイルに "may be a
      ;; binary file" の確認を出し、後で送る q がそれに消費されるため。
      (spectreshell-eshell-test--send
       buf (format "less %s"
                    (expand-file-name "LICENSE" spectreshell-test--repo-root)))
      (should (spectreshell-eshell-test--wait-until
               (lambda () (with-current-buffer buf
                            (and spectreshell-eshell--process
                                 (process-live-p spectreshell-eshell--process))))))
      (with-current-buffer buf
        (should spectreshell-semi-char-mode))
      ;; `eshell-exec-visual' would have created and displayed a new
      ;; `term-mode' buffer; none should exist here.
      (should (= buffer-count-before (length (buffer-list))))
      (process-send-string (with-current-buffer buf spectreshell-eshell--process) "q")
      (should (spectreshell-eshell-test--wait-for-command buf))
      (with-current-buffer buf
        (should-not spectreshell-semi-char-mode)))))

;; ---------------------------------------------------------------------
;; ウィンドウサイズ変化への追従
;; ---------------------------------------------------------------------

(ert-deftest spectreshell-eshell-test-window-size-change-resizes-terminal-and-pty ()
  "ウィンドウサイズ変化で端末と PTY の両方が新サイズになる。
バッファをウィンドウに出さずに検証するため、追従先ウィンドウの決定と
その計測、および pty へのサイズの通知
\(`spectreshell-eshell--set-window-size') をスタブする。"
  (with-temp-buffer
    (let ((obj (spectreshell-start (current-buffer) 24 80 #'ignore))
          (pty-size nil))
      (setq spectreshell-eshell--terminals (list (cons 'fake-proc obj)))
      (cl-letf (((symbol-function 'spectreshell-eshell--window)
                 (lambda (_buffer) 'fake-window))
                ((symbol-function 'window-body-height) (lambda (_w) 30))
                ((symbol-function 'window-max-chars-per-line) (lambda (_w) 100))
                ((symbol-function 'spectreshell-eshell--set-window-size)
                 (lambda (_proc rows cols) (setq pty-size (cons rows cols)))))
        (spectreshell-eshell--window-size-change 'fake-window)
        (should (= (spectreshell-rows obj) 30))
        (should (= (spectreshell-cols obj) 100))
        (should (equal pty-size '(30 . 100)))
        ;; サイズ不変なら resize も ioctl も走らない。
        (setq pty-size nil)
        (spectreshell-eshell--window-size-change 'fake-window)
        (should (null pty-size))))))

(defmacro spectreshell-eshell-test--with-two-windows (buffer-var top bottom &rest body)
  "同一バッファを縦 2 分割して両方に表示し、BODY を実行する。
BUFFER-VAR にそのバッファ、TOP / BOTTOM に上下のウィンドウを束縛する。
選択ウィンドウは上側にしておく。終了時に元のウィンドウ構成へ戻す。"
  (declare (indent 3))
  `(let ((,buffer-var (generate-new-buffer " *spectreshell-two-windows*"))
         (config (current-window-configuration)))
     (unwind-protect
         (let* ((,top (selected-window))
                (,bottom (progn (set-window-buffer ,top ,buffer-var)
                                (split-window ,top))))
           (set-window-buffer ,bottom ,buffer-var)
           ;; 上下で本文行数を変えて、どちらが採られたか区別できるようにする。
           (window-resize ,top -2)
           (select-window ,top)
           ,@body)
       (set-window-configuration config)
       (kill-buffer ,buffer-var))))

(ert-deftest spectreshell-eshell-test-terminal-size-prefers-selected-window ()
  "同一バッファが 2 ウィンドウに出ていたら、選択ウィンドウのサイズを採る。"
  (spectreshell-eshell-test--with-two-windows buf top bottom
    (should-not (= (window-body-height top) (window-body-height bottom)))
    (should (equal (cons (window-body-height top) (window-max-chars-per-line top))
                   (spectreshell-eshell--terminal-size buf)))
    (select-window bottom)
    (should (equal (cons (window-body-height bottom)
                         (window-max-chars-per-line bottom))
                   (spectreshell-eshell--terminal-size buf)))))

(ert-deftest spectreshell-eshell-test-window-size-change-follows-selected-window ()
  "サイズ変更 hook は、呼ばれた引数によらず選択ウィンドウのサイズに揃える。
hook はバッファを表示する各ウィンドウについて呼ばれるので、引数の
ウィンドウに合わせると最後に処理された方が勝ち、利用者がカーソルを
置いているウィンドウとは無関係なサイズが残る。"
  (spectreshell-eshell-test--with-two-windows buf top bottom
    (with-current-buffer buf
      (let ((obj (spectreshell-start buf 5 5 #'ignore))
            (pty-size nil))
        (setq spectreshell-eshell--terminals (list (cons 'fake-proc obj)))
        (cl-letf (((symbol-function 'spectreshell-eshell--set-window-size)
                   (lambda (_proc rows cols) (setq pty-size (cons rows cols)))))
          ;; 下のウィンドウについて呼ばれても、選択中の上のウィンドウが勝つ。
          (spectreshell-eshell--window-size-change bottom)
          (should (= (spectreshell-rows obj) (window-body-height top)))
          (should (equal pty-size (cons (window-body-height top)
                                        (window-max-chars-per-line top))))
          ;; 続けて上のウィンドウについて呼ばれてもサイズは変わらない。
          (setq pty-size nil)
          (spectreshell-eshell--window-size-change top)
          (should (null pty-size))
          ;; 選択が下へ移れば、次の呼び出しから下のサイズになる。
          (select-window bottom)
          (spectreshell-eshell--window-size-change top)
          (should (= (spectreshell-rows obj) (window-body-height bottom)))
          (should (equal pty-size (cons (window-body-height bottom)
                                        (window-max-chars-per-line bottom)))))))))

(ert-deftest spectreshell-eshell-test-window-size-change-ignores-zero-sized-window ()
  "本文 0 行 / 0 桁のウィンドウは無視し、直前のサイズを保つ。
`window-max-chars-per-line' は本文 1 桁のウィンドウで 0 を返し、
0 桁の端末は作れない。redisplay 中に走る hook がそこで signal すると
`Error muted by safe_call' で握り潰され、端末だけが古いサイズのまま
pty と食い違う。"
  (with-temp-buffer
    (let ((obj (spectreshell-start (current-buffer) 24 80 #'ignore))
          (pty-size nil))
      (setq spectreshell-eshell--terminals (list (cons 'fake-proc obj)))
      (cl-letf (((symbol-function 'spectreshell-eshell--window)
                 (lambda (_buffer) 'fake-window))
                ((symbol-function 'window-body-height) (lambda (_w) 0))
                ((symbol-function 'window-max-chars-per-line) (lambda (_w) 0))
                ((symbol-function 'spectreshell-eshell--set-window-size)
                 (lambda (_proc rows cols) (setq pty-size (cons rows cols)))))
        (spectreshell-eshell--window-size-change 'fake-window)
        (should (= (spectreshell-rows obj) 24))
        (should (= (spectreshell-cols obj) 80))
        (should (null pty-size)))
      ;; 0 なのが片側だけでも同じ (0 桁の端末は行数によらず作れない)。
      (cl-letf (((symbol-function 'spectreshell-eshell--window)
                 (lambda (_buffer) 'fake-window))
                ((symbol-function 'window-body-height) (lambda (_w) 30))
                ((symbol-function 'window-max-chars-per-line) (lambda (_w) 0))
                ((symbol-function 'spectreshell-eshell--set-window-size)
                 (lambda (_proc rows cols) (setq pty-size (cons rows cols)))))
        (spectreshell-eshell--window-size-change 'fake-window)
        (should (= (spectreshell-rows obj) 24))
        (should (null pty-size))))))

(ert-deftest spectreshell-eshell-test-window-size-change-resizes-every-attached-terminal ()
  "ウィンドウサイズ変化は attach 済みの全端末に及ぶ。
背景ジョブは前景ジョブと同じウィンドウを共有するので、前景の分だけ
リサイズすると背景ジョブの画面幅だけが古いままになる。"
  (with-temp-buffer
    (let* ((background (spectreshell-start (current-buffer) 24 80 #'ignore))
           (foreground (spectreshell-start (current-buffer) 24 80 #'ignore))
           (pty-sizes nil))
      (setq spectreshell-eshell--terminals
            (list (cons 'fake-bg-proc background) (cons 'fake-fg-proc foreground))
            spectreshell--current foreground)
      (cl-letf (((symbol-function 'spectreshell-eshell--window)
                 (lambda (_buffer) 'fake-window))
                ((symbol-function 'window-body-height) (lambda (_w) 30))
                ((symbol-function 'window-max-chars-per-line) (lambda (_w) 100))
                ((symbol-function 'spectreshell-eshell--set-window-size)
                 (lambda (proc rows cols) (push (list proc rows cols) pty-sizes))))
        (spectreshell-eshell--window-size-change 'fake-window)
        (should (= (spectreshell-rows background) 30))
        (should (= (spectreshell-cols background) 100))
        (should (member '(fake-bg-proc 30 100) pty-sizes))
        (should (member '(fake-fg-proc 30 100) pty-sizes))))))

(ert-deftest spectreshell-eshell-test-window-configuration-change-keeps-pty-at-terminal-size ()
  "ウィンドウ構成の変化の後も、子が見る pty のサイズは端末のサイズと同じ。
Emacs 標準の `window--adjust-process-windows' は、プロセスのバッファを
表示するウィンドウのうち最小のサイズを pty に設定する。端末は
`spectreshell-eshell--window' の規則で決めたサイズなので、それに従うと
子が見るサイズだけが端末とずれる。"
  (spectreshell-eshell-test--with-eshell buf
    (save-window-excursion
      (switch-to-buffer buf)
      (delete-other-windows)
      (spectreshell-eshell-test--send buf "*sh -c 'echo READY; read x; stty size'")
      (let* ((proc (spectreshell-eshell-test--wait-for-foreground buf))
             (obj (process-get proc 'spectreshell-eshell-terminal))
             (expected (format "%d %d" (spectreshell-rows obj) (spectreshell-cols obj))))
        ;; 子の pty の大きさを決める stty が済むまで待つ。
        (should (spectreshell-eshell-test--wait-until
                 (lambda () (with-current-buffer buf
                              (string-match-p "^READY" (buffer-string))))))
        (set-window-buffer (split-window nil 5) buf)
        (with-current-buffer buf
          (run-hooks 'window-configuration-change-hook))
        (process-send-string proc "\n")
        (should (spectreshell-eshell-test--wait-for-command buf))
        (with-current-buffer buf
          (should (string-match-p (concat "^" expected "$") (buffer-string))))))))

(ert-deftest spectreshell-eshell-test-frame-deletion-resizes-terminal-and-pty ()
  "フレームを消した後は、残ったウィンドウの規則で端末と pty を合わせ直す。
残ったフレームのウィンドウはサイズが変わらないので
`window-size-change-functions' が呼ばれず、消したフレームのサイズが
残る。"
  (let ((was-on spectreshell-eshell-mode))
    (unwind-protect
        (progn
          (spectreshell-eshell-mode 1)
          (spectreshell-eshell-test--with-two-windows buf top _bottom
            (with-current-buffer buf
              (let ((obj (spectreshell-start buf 5 5 #'ignore))
                    (pty-size nil))
                (setq spectreshell-eshell--terminals (list (cons 'fake-proc obj)))
                (cl-letf (((symbol-function 'spectreshell-eshell--set-window-size)
                           (lambda (_proc rows cols) (setq pty-size (cons rows cols)))))
                  (run-hook-with-args 'after-delete-frame-functions (selected-frame))
                  (should (= (spectreshell-rows obj) (window-body-height top)))
                  (should (equal pty-size (cons (window-body-height top)
                                                (window-max-chars-per-line top)))))))))
      (spectreshell-eshell-mode (if was-on 1 -1)))))

(defun spectreshell-eshell-test--wait-for-attach (buffer)
  "BUFFER で新しい端末が attach されるまで待ち、そのプロセスを返す。"
  (spectreshell-eshell-test--wait-until
   (lambda () (car (car (buffer-local-value
                         'spectreshell-eshell--terminals buffer))))))

(ert-deftest spectreshell-eshell-test-background-job-leaves-command-line-usable ()
  "背景ジョブ実行中もコマンドラインに文字を打てる。
`cmd &' の間バッファ全体が semi-char モードになると、打った文字は
背景ジョブの pty へ送られてコマンドラインに入らず、RET も
`eshell-send-input' に届かないので入力が黙って捨てられる。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "sleep 5 &")
    (should (spectreshell-eshell-test--wait-for-attach buf))
    (with-current-buffer buf
      ;; 背景ジョブは端末領域と描画だけを持ち、キーボードは奪わない。
      (should-not spectreshell-semi-char-mode)
      (should (null spectreshell--current))
      (goto-char (point-max))
      (should (eq (key-binding "e") 'self-insert-command)))))

(ert-deftest spectreshell-eshell-test-foreground-command-runs-during-background-job ()
  "背景ジョブ実行中でも前景コマンドが実行され、出力がバッファに現れる。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "sleep 5 &")
    (should (spectreshell-eshell-test--wait-for-attach buf))
    (spectreshell-eshell-test--send buf "printf 'FG-OUTPUT\\n'")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (with-current-buffer buf
      (should (member "FG-OUTPUT"
                      (mapcar #'string-trim-right
                              (split-string (buffer-string) "\n")))))))

(ert-deftest spectreshell-eshell-test-background-and-foreground-regions-do-not-interleave ()
  "背景ジョブが出力し続けていても前景の出力行は連続したまま残る。
領域が交錯すると、前景の出力の途中に背景ジョブの行が割り込んだり
上書きされたりする。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send
     buf (concat "sh -c 'i=0; while [ $i -lt 12 ]; do echo BG-$i; "
                  "sleep 0.1; i=$((i+1)); done' &"))
    (let ((bg-proc (spectreshell-eshell-test--wait-for-attach buf)))
      (should bg-proc)
      (spectreshell-eshell-test--send buf "printf 'FG-0\\nFG-1\\nFG-2\\n'")
      (should (spectreshell-eshell-test--wait-for-command buf))
      (should (spectreshell-eshell-test--wait-until
               (lambda () (not (process-live-p bg-proc)))))
      (with-current-buffer buf
        (let* ((lines (mapcar #'string-trim-right
                              (split-string (buffer-string) "\n")))
               (at (seq-position lines "FG-0")))
          ;; 前景の 3 行は割り込まれずに並んでいる。
          (should at)
          (should (equal (seq-subseq lines at (+ at 3)) '("FG-0" "FG-1" "FG-2")))
          ;; 背景ジョブの出力も 1 行も欠けていない。
          (dolist (n (number-sequence 0 11))
            (should (member (format "BG-%d" n) lines))))))))

(ert-deftest spectreshell-eshell-test-background-output-keeps-command-line-point ()
  "背景ジョブが出力しても、コマンドライン上の point は引きずられない。
point がカーソルへ引き戻されると、打ち込んだ文字の途中にカーソルが
飛んで入力が壊れる。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send
     buf (concat "sh -c \'i=0; while [ $i -lt 12 ]; do echo BG-$i; "
                  "sleep 0.1; i=$((i+1)); done\' &"))
    (should (spectreshell-eshell-test--wait-for-attach buf))
    (with-current-buffer buf
      (goto-char (point-max))
      (insert "abc"))
    ;; 入力後に少なくとも 1 行、背景ジョブの出力が届くまで待つ。
    (should (spectreshell-eshell-test--wait-until
             (lambda () (with-current-buffer buf
                          (string-match-p "BG-4" (buffer-string))))))
    (with-current-buffer buf
      (should (= (point) (point-max)))
      (should (string-suffix-p "abc" (buffer-string))))))

(ert-deftest spectreshell-eshell-test-background-job-exit-keeps-foreground-semi-char ()
  "前景ジョブ実行中に背景ジョブが終わっても semi-char モードは解除されない。
解除されると、前景ジョブへのキー入力がそこで途切れる。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "sleep 0.3 &")
    (let ((bg-proc (spectreshell-eshell-test--wait-for-attach buf)))
      (should bg-proc)
      (spectreshell-eshell-test--send buf "sleep 2")
      (should (spectreshell-eshell-test--wait-until
               (lambda () (with-current-buffer buf spectreshell-semi-char-mode))))
      (should (spectreshell-eshell-test--wait-until
               (lambda () (not (process-live-p bg-proc)))))
      (with-current-buffer buf
        (should spectreshell-semi-char-mode)
        (should spectreshell--current)
        (kill-process spectreshell-eshell--process))
      (should (spectreshell-eshell-test--wait-for-command buf)))))

(ert-deftest spectreshell-eshell-test-attached-child-has-no-columns-lines ()
  "attach した子プロセスの環境に COLUMNS/LINES が無い。
spectreshell の端末幅は `window-max-chars-per-line' (tty では継続グリフ
のぶん `window-body-width' より 1 小さい) なので、eshell 本体が
`window-body-width' で export する COLUMNS を残すと子から見た幅が
環境変数と TIOCGWINSZ で食い違う。pty を付けた実行では TIOCGWINSZ を
唯一の情報源にするため、両方とも子へ渡らないことを検査する。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send
     buf "sh -c 'echo COLUMNS=${COLUMNS-unset} LINES=${LINES-unset}'")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (with-current-buffer buf
      (let ((lines (mapcar #'string-trim-right
                           (split-string (buffer-string) "\n"))))
        (should (member "COLUMNS=unset LINES=unset" lines))))))

(ert-deftest spectreshell-eshell-test-attached-child-drops-inherited-columns ()
  "Emacs が親から継いだ COLUMNS/LINES も attach した子には渡らない。
eshell の alias 経由の export を止めるだけでは、Emacs 自身の環境に
COLUMNS が入っていた場合 (それを export するシェルから起動したとき) に
古い値がそのまま子へ流れる。値の出所によらず pty のサイズだけが子に
見えることを検査する。"
  (spectreshell-eshell-test--with-eshell buf
    (let ((process-environment
           (append '("COLUMNS=100" "LINES=50") process-environment)))
      (spectreshell-eshell-test--send
       buf "sh -c 'echo COLUMNS=${COLUMNS-unset} LINES=${LINES-unset}'"))
    (should (spectreshell-eshell-test--wait-for-command buf))
    (with-current-buffer buf
      (let ((lines (mapcar #'string-trim-right
                           (split-string (buffer-string) "\n"))))
        (should (member "COLUMNS=unset LINES=unset" lines))))))

(ert-deftest spectreshell-eshell-test-unattached-child-keeps-eshell-columns ()
  "attach しない段では eshell 本体の COLUMNS/LINES export が残る。
パイプの最終段以外は pty を持たず TIOCGWINSZ で幅を知れないので、
eshell が渡す値を取り上げてしまうと幅の手掛かりが無くなる。値そのもの
ではなく数値が渡っていることを検査する (幅は実行環境依存のため)。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send
     buf "sh -c 'echo COLUMNS=${COLUMNS-unset} LINES=${LINES-unset}' | cat")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (with-current-buffer buf
      (should-not (string-search "/dev/tty" (buffer-string)))
      (let ((lines (mapcar #'string-trim-right
                           (split-string (buffer-string) "\n"))))
        (should (seq-find (lambda (line)
                            (string-match-p
                             "\\`COLUMNS=[0-9]+ LINES=[0-9]+\\'" line))
                          lines))))))

;; ---------------------------------------------------------------------
;; クライアント側の TERM_PROGRAM の引き継ぎ
;; ---------------------------------------------------------------------

(defmacro spectreshell-eshell-test--with-frame-parameters (parameters &rest body)
  "選択中のフレームに PARAMETERS (alist) を設定して BODY を実行する。
emacsclient のフレームを batch で模すため。BODY の後で元の値に戻す。"
  (declare (indent 1))
  (let ((saved (gensym "spectreshell-eshell-test-saved")))
    `(let ((,saved (mapcar (lambda (p) (cons (car p) (frame-parameter nil (car p))))
                           ,parameters)))
       (unwind-protect
           (progn (modify-frame-parameters nil ,parameters)
                  ,@body)
         (modify-frame-parameters nil ,saved)))))

(defun spectreshell-eshell-test--term-program-seen-by-child (environment)
  "ENVIRONMENT を Emacs の環境にして子が見た TERM_PROGRAM(_VERSION) を返す。
戻り値は \"TP=... TPV=...\" の行で、無い変数は unset と書く。"
  (let (seen)
    (spectreshell-eshell-test--with-eshell buf
      (let ((process-environment (append environment process-environment)))
        (spectreshell-eshell-test--send
         buf (concat "sh -c 'echo TP=${TERM_PROGRAM-unset}"
                     " TPV=${TERM_PROGRAM_VERSION-unset}'")))
      (should (spectreshell-eshell-test--wait-for-command buf))
      (with-current-buffer buf
        (setq seen (seq-find (lambda (line) (string-prefix-p "TP=" line))
                             (mapcar #'string-trim-right
                                     (split-string (buffer-string) "\n"))))))
    seen))

(ert-deftest spectreshell-eshell-test-child-gets-client-term-program ()
  "emacsclient の環境にある TERM_PROGRAM(_VERSION) が子へそのまま渡る。
直結では ssh 先のアプリが外側の端末から送られた値を見るので、daemon
自身の環境の値ではなくクライアントの値が見えることを検査する。"
  (spectreshell-eshell-test--with-frame-parameters
      '((environment "TERM_PROGRAM=ghostty" "TERM_PROGRAM_VERSION=1.3.1"))
    (should (equal (spectreshell-eshell-test--term-program-seen-by-child
                    '("TERM_PROGRAM=daemon" "TERM_PROGRAM_VERSION=0.1"))
                   "TP=ghostty TPV=1.3.1"))))

(ert-deftest spectreshell-eshell-test-child-drops-term-program-missing-from-client ()
  "emacsclient の環境に無い TERM_PROGRAM(_VERSION) は子に渡らない。
daemon の値は daemon を起動した端末のもので、今見ている端末とは関係が
無い。直結で ssh が送らなかったときと同じく、どちらも未設定になる。"
  (spectreshell-eshell-test--with-frame-parameters
      '((environment "HOME=/nonexistent"))
    (should (equal (spectreshell-eshell-test--term-program-seen-by-child
                    '("TERM_PROGRAM=daemon" "TERM_PROGRAM_VERSION=0.1"))
                   "TP=unset TPV=unset"))))

(ert-deftest spectreshell-eshell-test-child-gets-term-program-of-frame-made-from-client ()
  "client のフレームから作ったフレームでも、client の環境の値が子へ渡る。
`make-frame' は `environment' を引き継がず `client' だけを引き継ぐので、
そのフレームで始めたコマンドにも同じ端末の値が見えることを検査する。"
  (let ((client (make-pipe-process :name "spectreshell-test-client" :noquery t)))
    (unwind-protect
        (progn
          (process-put client 'env '("TERM_PROGRAM=ghostty"
                                     "TERM_PROGRAM_VERSION=1.3.1"))
          (spectreshell-eshell-test--with-frame-parameters
              `((environment) (client . ,client))
            (should (equal (spectreshell-eshell-test--term-program-seen-by-child
                            '("TERM_PROGRAM=daemon"))
                           "TP=ghostty TPV=1.3.1"))))
      (delete-process client))))

(ert-deftest spectreshell-eshell-test-child-keeps-emacs-term-program-outside-client ()
  "emacsclient のフレームでなければ Emacs 自身の TERM_PROGRAM が渡る。
`emacs -nw' を端末から直接起動したときは Emacs の環境がその端末の
環境なので、取り上げると直結より情報が減る。"
  (spectreshell-eshell-test--with-frame-parameters '((environment) (client))
    (should (equal (spectreshell-eshell-test--term-program-seen-by-child
                    '("TERM_PROGRAM=ghostty" "TERM_PROGRAM_VERSION=1.3.1"))
                   "TP=ghostty TPV=1.3.1"))))

;; ---------------------------------------------------------------------
;; タイトルの中継 (L-43)
;; ---------------------------------------------------------------------

(ert-deftest spectreshell-eshell-test-child-title-reaches-outer-terminal ()
  "`spectreshell-eshell-mode' の下では、子のタイトルが外側の端末の
タブ名に届く。直結ではアプリのタイトルがタブ名になるため。モードを切ると
届けない。"
  (let (sent)
    (cl-letf (((symbol-function 'spectreshell--relay-terminals)
               (lambda (_) '(t1)))
              ((symbol-function 'send-string-to-terminal)
               (lambda (string terminal) (push (cons string terminal) sent))))
      (spectreshell-eshell-test--with-eshell buf
        (spectreshell-eshell-test--send buf "printf '\\033]2;hi\\007'")
        (should (spectreshell-eshell-test--wait-for-command buf)))
      (should (member '("\e]2;hi\a" . t1) sent)))
    (let ((was-on spectreshell-eshell-mode))
      (unwind-protect
          (progn
            (spectreshell-eshell-mode -1)
            (should-not (memq #'spectreshell-relay-title
                              spectreshell-title-functions)))
        (spectreshell-eshell-mode (if was-on 1 -1))))))

;; ---------------------------------------------------------------------
;; 同梱 terminfo の自動検出
;; ---------------------------------------------------------------------

(defmacro spectreshell-eshell-test--with-fake-library (root-var files &rest body)
  "Run BODY with ROOT-VAR bound to a fresh temp dir laid out per FILES.
FILES is a list of relative paths; each is created as an empty file (or
directory, if it ends in \"/\"), with intermediate directories made as
needed.  Deletes ROOT-VAR's whole tree afterwards regardless of how BODY
exits."
  (declare (indent 2))
  `(let ((,root-var (make-temp-file "spectreshell-terminfo-test" t)))
     (unwind-protect
         (progn
           (dolist (rel ,files)
             (let ((path (expand-file-name rel ,root-var)))
               (if (string-suffix-p "/" rel)
                   (make-directory path t)
                 (make-directory (file-name-directory path) t)
                 (with-temp-file path (insert ";; stub")))))
           ,@body)
       (delete-directory ,root-var t))))

(ert-deftest spectreshell-eshell-test-detect-terminfo-directory-finds-local-zig-out ()
  "ライブラリと同じディレクトリの zig-out/share/terminfo を検出できる
(ローカルの `zig build'/`just build' チェックアウトの配置)。"
  (spectreshell-eshell-test--with-fake-library
      root '("spectreshell.el" "zig-out/share/terminfo/")
    (let ((load-path (cons root load-path)))
      (should (equal (spectreshell--detect-terminfo-directory)
                      (expand-file-name "zig-out/share/terminfo" root))))))

(ert-deftest spectreshell-eshell-test-detect-terminfo-directory-finds-nix-layout ()
  "nix パッケージの配置 ($out/share/emacs/site-lisp から見た
../../terminfo == $out/share/terminfo) を検出できる。"
  (spectreshell-eshell-test--with-fake-library
      root '("share/emacs/site-lisp/spectreshell.el" "share/terminfo/")
    (let ((load-path (cons (expand-file-name "share/emacs/site-lisp" root) load-path)))
      (should (equal (spectreshell--detect-terminfo-directory)
                      (expand-file-name "share/terminfo" root))))))

(ert-deftest spectreshell-eshell-test-detect-terminfo-directory-nil-when-absent ()
  "候補ディレクトリがどちらも存在しなければ nil を返す。"
  (spectreshell-eshell-test--with-fake-library
      root '("spectreshell.el")
    (let ((load-path (cons root load-path)))
      (should (null (spectreshell--detect-terminfo-directory))))))

;; ---------------------------------------------------------------------
;; TERM 決定ロジック (xterm-ghostty -> xterm-256color フォールバック)
;; ---------------------------------------------------------------------

(ert-deftest spectreshell-eshell-test-effective-term-name-falls-back-without-terminfo ()
  "既定値 xterm-ghostty のまま terminfo が見つからなければ xterm-256color にフォールバックする。"
  (let ((spectreshell-term-name "xterm-ghostty")
        (spectreshell-terminfo-directory nil))
    (should (equal (spectreshell-eshell--effective-term-name) "xterm-256color"))))

(ert-deftest spectreshell-eshell-test-effective-term-name-keeps-xterm-ghostty-when-terminfo-found ()
  "terminfo が見つかっていれば xterm-ghostty のまま送出する。"
  (let ((spectreshell-term-name "xterm-ghostty")
        (spectreshell-terminfo-directory "/some/dir"))
    (should (equal (spectreshell-eshell--effective-term-name) "xterm-ghostty"))))

(ert-deftest spectreshell-eshell-test-effective-term-name-respects-explicit-override ()
  "TERM をユーザーが明示的に変更していれば terminfo の有無に関わらずそのまま使う。"
  (let ((spectreshell-term-name "screen")
        (spectreshell-terminfo-directory nil))
    (should (equal (spectreshell-eshell--effective-term-name) "screen"))))

;; ---------------------------------------------------------------------
;; pty ラッパ
;; ---------------------------------------------------------------------

(ert-deftest spectreshell-eshell-test-wrap-command-passes-argv-through ()
  "ラッパ越しでもプログラム名と全引数がそのまま子プロセスに届く。"
  (let* ((wrapped (spectreshell-eshell--wrap-command-for-pty
                   (list "printf" "%s|" "x" "y") 24 80))
         (out (with-output-to-string
                (with-current-buffer standard-output
                  (apply #'call-process (car wrapped) nil (list t nil) nil (cdr wrapped))))))
    (should (equal out "x|y|"))))

(ert-deftest spectreshell-eshell-test-wrap-command-passes-dot-dot-argument ()
  "\"..\" のような引数もラッパの内部事情に左右されずそのまま渡る。"
  (let* ((wrapped (spectreshell-eshell--wrap-command-for-pty
                   (list "printf" "%s|" ".." "z") 24 80))
         (out (with-output-to-string
                (with-current-buffer standard-output
                  (apply #'call-process (car wrapped) nil (list t nil) nil (cdr wrapped))))))
    (should (equal out "..|z|"))))

(defun spectreshell-eshell-test--without-ctty (command)
  "Return COMMAND wrapped so that it runs without a controlling terminal.
Uses perl's `POSIX::setsid' after a fork (a session leader cannot call
setsid again, and the child Emacs spawns on a pty already is one) rather
than util-linux's setsid(1), which darwin does not ship; the wrapper
must run on every platform the ERT does.  The parent waits for the
child and relays its exit status, like `setsid -w'."
  (append
   (list "perl" "-MPOSIX" "-e"
         (concat "my $pid = fork; defined $pid or die \"fork: $!\"; "
                 "if ($pid) { waitpid $pid, 0; exit $? >> 8 } "
                 "defined POSIX::setsid() or die \"setsid: $!\"; "
                 "exec { $ARGV[0] } @ARGV or die \"exec: $!\"")
         "--")
   command))

(ert-deftest spectreshell-eshell-test-without-ctty-drops-controlling-terminal ()
  "`--without-ctty' の子は `(pipe . pty)' でも制御端末を持たない。
下の pty ラッパのテストが頼る前提そのものを、同じ起動形で確かめる。
/dev/tty を開いて ENXIO になることが「制御端末が無い」の定義
(Linux は tty_open_proc_set_tty、macOS は cttyopen)。ENOENT など他の
失敗は前提が確かめられていないので、緑にしない。"
  (let ((buffer (generate-new-buffer " *spectreshell-ctty-test*")))
    (unwind-protect
        (let ((proc (make-process
                     :name "spectreshell-ctty-test"
                     :buffer buffer
                     :command (spectreshell-eshell-test--without-ctty
                               (list "perl" "-e"
                                     (concat "print(open(my $fh, '<', '/dev/tty') ? \"ctty\" "
                                             ": ($!{ENXIO} ? \"noctty\" : \"err:$!\"))")))
                     :connection-type '(pipe . pty)
                     :coding 'no-conversion
                     :noquery t)))
          (should (spectreshell-eshell-test--wait-until
                   (lambda () (not (process-live-p proc)))))
          (with-current-buffer buffer
            ;; 1 行目だけを見る。2 行目以降は sentinel の "Process ... finished"。
            (should (equal (car (split-string (buffer-string) "\n")) "noctty"))))
      (kill-buffer buffer))))

(ert-deftest spectreshell-eshell-test-wrap-command-sanitizes-pty-without-ctty ()
  "制御端末を持たない子でも、ラッパは pty の termios を正しエラーを漏らさない。
パイプ最終段の子は出力側だけが pty で、制御端末を持つとは限らない
(macOS の Emacs は `(pipe . pty)' の子に pty を制御端末として与えない)。
`--without-ctty' でその状況を作り、ONLCR が効いた出力になること (LF が
CRLF になること) と、端末を開けなかった旨のエラーが出力に混じらない
ことを見る。"
  (let* ((wrapped (spectreshell-eshell--wrap-command-for-pty
                   (list "printf" "a\\nb\\n") 24 80))
         (buffer (generate-new-buffer " *spectreshell-wrap-test*")))
    (unwind-protect
        (let ((proc (make-process
                     :name "spectreshell-wrap-test"
                     :buffer buffer
                     :command (spectreshell-eshell-test--without-ctty wrapped)
                     :connection-type '(pipe . pty)
                     :coding 'no-conversion
                     :noquery t)))
          (should (spectreshell-eshell-test--wait-until
                   (lambda () (not (process-live-p proc)))))
          (with-current-buffer buffer
            (should (string-search "a\r\nb\r\n" (buffer-string)))
            (should-not (string-search "/dev/tty" (buffer-string)))
            (should-not (string-search "stty:" (buffer-string)))))
      (kill-buffer buffer))))

(defun spectreshell-eshell-test--gnu-stty-p ()
  "Return non-nil if the `stty\' on PATH is GNU coreutils\'."
  (with-temp-buffer
    (ignore-errors (call-process "stty" nil t nil "--version"))
    (and (string-search "GNU coreutils" (buffer-string)) t)))

(ert-deftest spectreshell-eshell-test-wrap-command-restores-erase ()
  "ラッパを通した子の pty は erase 文字として DEL (^?) を持つ。
Emacs は子の pty の VERASE を無効にして渡すので、そのままでは vim が
backspace のキーコード (t_kb) を termios から決められず、画面に ^? が
出る。darwin ではその VERASE を戻せる `stty\' が無い (Apple の sane は
flag word しか写さない) ので、ラッパが自分で erase を渡す必要がある。

darwin で GNU の `stty\' が引かれていたら、このテストは守りたい経路を
一度も通っていない。skip ではなく失敗にする。"
  (let ((wrapped (spectreshell-eshell--wrap-command-for-pty
                  (list "/bin/sh" "-c" "stty -a <&1") 24 80))
        (buffer (generate-new-buffer " *spectreshell-erase-test*")))
    (when (eq system-type 'darwin)
      (should-not (spectreshell-eshell-test--gnu-stty-p)))
    (unwind-protect
        (let ((proc (make-process
                     :name "spectreshell-erase-test"
                     :buffer buffer
                     :command wrapped
                     :connection-type '(pipe . pty)
                     :coding 'no-conversion
                     :noquery t)))
          (should (spectreshell-eshell-test--wait-until
                   (lambda () (not (process-live-p proc)))))
          (with-current-buffer buffer
            (should (string-search "erase = ^?" (buffer-string)))))
      (kill-buffer buffer))))

(ert-deftest spectreshell-eshell-test-wrap-command-erase-survives-glob-in-cwd ()
  "子の作業ディレクトリの中身に関わらず erase は ^? になる。
ラッパの `stty\' 引数はシェルの単語として解釈されるので、 =^?= の =?= は
1 文字にマッチする glob になる。子の cwd は eshell の cwd、つまり利用者
の持ち物なので、 =^x= のようなファイルが 1 つあるだけで `stty\' は
=erase ^x= を渡され、erase が別の文字になる (診断は null device 行き
なので黙って起きる)。"
  (let ((dir (make-temp-file "spectreshell-glob-test" t))
        (buffer (generate-new-buffer " *spectreshell-glob-test*")))
    (unwind-protect
        (let* ((default-directory (file-name-as-directory dir))
               (proc (progn
                       (write-region "" nil (expand-file-name "^x" dir))
                       (make-process
                        :name "spectreshell-glob-test"
                        :buffer buffer
                        :command (spectreshell-eshell--wrap-command-for-pty
                                  (list "/bin/sh" "-c" "stty -a <&1") 24 80)
                        :connection-type '(pipe . pty)
                        :coding 'no-conversion
                        :noquery t))))
          (should (spectreshell-eshell-test--wait-until
                   (lambda () (not (process-live-p proc)))))
          (with-current-buffer buffer
            (should (string-search "erase = ^?" (buffer-string)))))
      (kill-buffer buffer)
      (delete-directory dir t))))

(ert-deftest spectreshell-eshell-test-wrap-command-hides-failing-stty ()
  "`stty' が失敗しても、その診断がユーザーに見える出力に混じらない。
Emacs は pty を確保できなければ黙ってパイプに落とすので、ラッパが付く
のに fd 1 が端末でないことがありうる。そのとき `stty' は ENOTTY で
失敗するが、子の出力は素通しでなければならない。"
  (let* ((wrapped (spectreshell-eshell--wrap-command-for-pty
                   (list "printf" "ok\\n") 24 80))
         (stderr-file (make-temp-file "spectreshell-wrap-test-stderr")))
    (unwind-protect
        (let ((out (with-output-to-string
                     (with-current-buffer standard-output
                       (apply #'call-process (car wrapped) nil
                              (list t stderr-file) nil (cdr wrapped))))))
          (should (equal out "ok\n"))
          (should (equal "" (with-temp-buffer
                              (insert-file-contents stderr-file)
                              (buffer-string)))))
      (delete-file stderr-file))))

(ert-deftest spectreshell-eshell-test-wrap-command-hides-missing-stty ()
  "`stty' が PATH に無くても、その診断が出力に混じらず子は起動する。
ラッパは `stty' の存在を前提にできない。見つからないときに直せるのは
階段状の出力だけで、コマンドそのものは動かなければならない。"
  (let* ((printf (executable-find "printf"))
         (wrapped (spectreshell-eshell--wrap-command-for-pty
                   (list printf "ok\\n") 24 80))
         (stderr-file (make-temp-file "spectreshell-wrap-test-stderr")))
    (should printf)
    (unwind-protect
        (let* ((process-environment (cons "PATH=" process-environment))
               (out (with-output-to-string
                      (with-current-buffer standard-output
                        (apply #'call-process (car wrapped) nil
                               (list t stderr-file) nil (cdr wrapped))))))
          (should (equal out "ok\n"))
          (should (equal "" (with-temp-buffer
                              (insert-file-contents stderr-file)
                              (buffer-string)))))
      (delete-file stderr-file))))

(provide 'spectreshell-eshell-test)
;;; spectreshell-eshell-test.el ends here
