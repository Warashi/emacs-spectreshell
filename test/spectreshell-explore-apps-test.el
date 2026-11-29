;;; spectreshell-explore-apps-test.el --- 探索的テスト (apps) の Probe -*- lexical-binding: t; -*-

;; 2026-09-05 の探索的テスト (worker 5 / 方向名 apps) で実アプリを動かして
;; 見つけた欠陥のうち、batch Emacs でも再現できるものを固定したファイル。
;; 起票時は `:expected-result :failed' の Probe だったが、L-24 の修正で
;; 通常の期待に反転済み (回帰テストとして残す)。パイプ最終段の入力の節は
;; M-17 の受け入れ基準で、未修正の項目に `:expected-result :failed' を付ける。
;; 観察の記録は docs/issues.org の該当項目を参照 (2026-09-05 の探索的テスト)。

(require 'ert)
(require 'eshell)
(require 'spectreshell-test-helper)
(require 'spectreshell)
(require 'spectreshell-eshell)
(require 'spectreshell-eshell-test)

;; ---------------------------------------------------------------------
;; M-<大文字> の束縛が SS3 (ESC O x) の decode を横取りする
;; ---------------------------------------------------------------------

(defun spectreshell-explore-apps-test--read-with-semi-char-map (bytes)
  "BYTES を semi-char モードのキーマップ下で `read-key-sequence' に読ませる。
`input-decode-map' には SS3 の矢印だけを入れておく (tty フレームの
Emacs が持っているのと同じ変換)。"
  (let ((decode (make-sparse-keymap)))
    (define-key decode "\eOA" [up])
    (define-key decode "\eOB" [down])
    (define-key decode "\eOC" [right])
    (define-key decode "\eOD" [left])
    (let ((input-decode-map decode)
          (overriding-terminal-local-map spectreshell-semi-char-mode-map)
          (unread-command-events (listify-key-sequence bytes)))
      (read-key-sequence-vector nil))))

(ert-deftest spectreshell-explore-apps-test-ss3-arrow-survives-meta-letter-binding ()
  "SS3 の矢印 (ESC O D) が M-O の束縛に食われて `left' へ decode されない。
tty の Emacs は smkx を出すので矢印は ESC O D で届くが、
`spectreshell-semi-char-mode-map' が M-O を束縛しているため
Emacs は ESC O の時点で完全な束縛を見つけてしまい、
`input-decode-map' の変換に到達しない。結果として子プロセスへは
ESC の落ちた \"OD\" が素の文字として届く。"
  (should (equal (spectreshell-explore-apps-test--read-with-semi-char-map "\eOD")
                 [left])))

(ert-deftest spectreshell-explore-apps-test-ss3-arrows-all-survive ()
  "上下左右の SS3 すべてが同じ理由で壊れる (M-A / M-B / M-C / M-D)。"
  (dolist (pair '(("\eOA" . [up]) ("\eOB" . [down])
                  ("\eOC" . [right]) ("\eOD" . [left])))
    (should (equal (spectreshell-explore-apps-test--read-with-semi-char-map (car pair))
                   (cdr pair)))))

;; ---------------------------------------------------------------------
;; パイプ最終段の入力 (F-apps-11 / F-apps-12 / L-39、issues.org の M-17)
;; ---------------------------------------------------------------------

(defun spectreshell-explore-apps-test--send-to-foreground (buffer bytes)
  "BUFFER の前景ジョブの端末へ、キー入力として BYTES を送る。"
  (with-current-buffer buffer
    (funcall (spectreshell-send-fn spectreshell--current) bytes)))

(defun spectreshell-explore-apps-test--output-line-p (buffer regexp)
  "BUFFER に REGEXP に一致する行があるまで待ち、あれば non-nil を返す。"
  (spectreshell-eshell-test--wait-until
   (lambda () (with-current-buffer buffer
                (save-excursion
                  (goto-char (point-min))
                  (re-search-forward regexp nil t))))))

(ert-deftest spectreshell-explore-apps-test-pipe-last-stage-reads-dev-tty ()
  "パイプ最終段の子が /dev/tty から読むと、打ったキーが届く (F-apps-11)。"
  :expected-result :failed
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send
     buf "seq 1 2 | sh -c 'read -r x < /dev/tty; echo GOT=[$x]'")
    (should (spectreshell-eshell-test--wait-for-foreground buf))
    (spectreshell-explore-apps-test--send-to-foreground buf "hello\r")
    (should (spectreshell-explore-apps-test--output-line-p buf "^GOT=\\[hello\\]"))
    (should (spectreshell-eshell-test--wait-for-command buf))))

(ert-deftest spectreshell-explore-apps-test-pipe-last-stage-less-quits-on-q ()
  "パイプ最終段の less は q で終わる (F-apps-11)。
less はキーを /dev/tty から読むので、入力が pty に届かなければ q も
届かず、SIGINT も無視するので抜けられない。"
  :expected-result :failed
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "seq 1 3 | less")
    (should (spectreshell-eshell-test--wait-for-foreground buf))
    (should (spectreshell-explore-apps-test--output-line-p buf "^2"))
    (spectreshell-explore-apps-test--send-to-foreground buf "q")
    (should (spectreshell-eshell-test--wait-for-command buf))))

(ert-deftest spectreshell-explore-apps-test-pipe-last-stage-c-c-c-c-interrupts ()
  "パイプ最終段の子も C-c C-c で tty ドライバの SIGINT を受けて終わる。"
  :expected-result :failed
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "seq 1 2 | sh -c 'echo READY; sleep 30'")
    (should (spectreshell-eshell-test--wait-for-foreground buf))
    (should (spectreshell-explore-apps-test--output-line-p buf "^READY"))
    (spectreshell-eshell-test--type buf "C-c C-c")
    (should (spectreshell-eshell-test--wait-for-command buf))))

(ert-deftest spectreshell-explore-apps-test-pipe-last-stage-stdin-has-no-response ()
  "端末クエリの応答はパイプ最終段の標準入力のデータに混ざらない (F-apps-12)。
前段を 2 秒生かして、応答が届いた後にも stdin が開いているようにする。
応答は実端末と同じく pty のエコーで画面には出るので、画面の文字では
なく od が stdin から読んだバイトで判定する。混ざると od の出力に応答の
ESC (033) が並ぶ。エコーは od の出力と同じ行の頭に ^[[1;1R として出る。"
  :expected-result :failed
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send
     buf "sh -c 'seq 1 2; sleep 2' | sh -c 'printf \"\\033[6n\"; od -An -c'")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (with-current-buffer buf
      (save-excursion
        (goto-char (point-min))
        (should (re-search-forward " +1 +\\\\n +2 +\\\\n *$" nil t))
        (should-not (string-search "033" (buffer-substring (line-beginning-position)
                                                           (line-end-position))))))))

(ert-deftest spectreshell-explore-apps-test-pipe-last-stage-opens-dev-tty ()
  "パイプ最終段の子は /dev/tty を開ける (L-39)。
Linux は開いた時点で制御端末になるので通る。macOS は Emacs が
`(pipe . pty)' の子に制御端末を与えず ENXIO になる。"
  :expected-result (if (eq system-type 'darwin) :failed :passed)
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "true | sh -c 'exec 3</dev/tty && echo ok'")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (with-current-buffer buf
      (should (string-match-p "^ok" (buffer-string))))))

;; 以下は M-17 の比較表で、入力を pty に届けても変わってはいけない行。

(ert-deftest spectreshell-explore-apps-test-pipe-last-stage-stdin-is-not-tty ()
  "パイプ最終段の子の標準入力は端末ではなくパイプのまま。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send
     buf "seq 1 2 | sh -c 'if test -t 0; then echo IN-TTY; else echo IN-PIPE; fi'")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (should (spectreshell-explore-apps-test--output-line-p buf "^IN-PIPE"))))

(ert-deftest spectreshell-explore-apps-test-pipe-last-stage-data-is-not-echoed ()
  "前段のデータは画面に出ない (端末の行規律を通らない)。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send
     buf "printf 'ZQ1\\nZQ2\\n' | sh -c 'read -r a; read -r b; echo GOT=$a$b'")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (should (spectreshell-explore-apps-test--output-line-p buf "^GOT=ZQ1ZQ2"))
    (with-current-buffer buf
      (should-not (string-match-p "^ZQ1$" (buffer-string))))))

(ert-deftest spectreshell-explore-apps-test-pipe-last-stage-data-keeps-control-chars ()
  "前段のデータの 0x03 はそのまま渡り、INTR に食われない。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "printf 'a\\003b\\n' | od -An -tx1")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (should (spectreshell-explore-apps-test--output-line-p buf "^ *61 03 62 0a"))))

(ert-deftest spectreshell-explore-apps-test-pipe-last-stage-data-keeps-long-line ()
  "前段の 5001 バイトの 1 行は欠けずに渡る (canonical の行長上限を受けない)。"
  (spectreshell-eshell-test--with-eshell buf
    (spectreshell-eshell-test--send buf "printf '%5000s\\n' x | wc -c")
    (should (spectreshell-eshell-test--wait-for-command buf))
    (should (spectreshell-explore-apps-test--output-line-p buf "^ *5001$"))))

(provide 'spectreshell-explore-apps-test)
;;; spectreshell-explore-apps-test.el ends here
