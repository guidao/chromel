;;; chromel-ime-test.el --- Tests for Chromel in-place Emacs IME -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'chromel)

(defvar rime-return-insert-raw)

(ert-deftest chromel-ime-translates-macos-keys-to-rime-keysyms ()
  "Keysym translation maps printable ASCII, special keys, and Ctrl combos."
  (should (equal (chromel-ime--translate-key 45 "n" "n" nil nil nil) '(?n . 0)))
  (should (equal (chromel-ime--translate-key 0 "A" "a" t nil nil) '(?A . 0)))
  (should (equal (chromel-ime--translate-key 49 " " " " nil nil nil) '(32 . 0)))
  (should (equal (chromel-ime--translate-key 51 "\177" "\177" nil nil nil) '(#xff08 . 0)))
  (should (equal (chromel-ime--translate-key 125 "" "" nil nil nil) '(#xff54 . 0)))
  (should (equal (chromel-ime--translate-key 116 "" "" nil nil nil) '(#xff55 . 0)))
  (should (equal (chromel-ime--translate-key 45 "\x0e" "n" nil t nil) '(?n . 4)))
  (should (equal (chromel-ime--translate-key 48 "\t" "\t" t nil nil) '(#xff09 . 1))))

(ert-deftest chromel-ime-composition-preedit-candidates-and-commit ()
  "Typing pinyin updates inline preedit and minibuffer, then Space commits text."
  (let ((chromel--pages (make-hash-table :test #'eql))
        (chromel--tabs nil)
        (chromel--session-inhibit t)
        commands messages
        (input "")
        (commit nil))
    (with-temp-buffer
      (chromel-mode)
      (setq chromel--id 9
            chromel-ime--enabled t)
      (puthash 9 (current-buffer) chromel--pages)
      (cl-letf (((symbol-function 'chromel--native-command)
                 (lambda (_id action arg) (push (cons action arg) commands)))
                ((symbol-function 'chromel-ime--display-minibuffer)
                 (lambda (msg) (push msg messages)))
                ((symbol-function 'chromel-ime--rime-ready-p) (lambda () t))
                ((symbol-function 'rime-lib-process-key)
                 (lambda (code _mask)
                   (cond
                    ((and (>= code ?a) (<= code ?z))
                     (setq input (concat input (char-to-string code))
                           commit nil)
                     t)
                    ((= code 32)
                     (setq commit (if (equal input "ni") "你" input)
                           input "")
                     t)
                    (t nil))))
                ((symbol-function 'rime-lib-get-commit) (lambda () commit))
                ((symbol-function 'rime-lib-get-context)
                 (lambda ()
                   (if (string-empty-p input)
                       '((composition (length . 0)))
                     `((composition (length . ,(length input)) (preedit . ,input))
                       (commit-text-preview . ,(if (equal input "ni") "你" input))))))
                ((symbol-function 'rime--has-composition)
                 (lambda (ctx) (> (alist-get 'length (alist-get 'composition ctx) 0) 0)))
                ((symbol-function 'rime--current-preedit)
                 (lambda () (if (equal input "ni") "你" input)))
                ((symbol-function 'rime--build-candidate-content)
                 (lambda () (if (string-empty-p input) "" (format "%s| 1. 你" input)))))
        ;; Type 'n'
        (chromel-ime--handle-key '(:seq 1 :keyCode 45 :modifiers 0 :text "n" :unmodified "n"
                                   :shift :false :control :false :meta :false))
        (should chromel-ime--composing)
        (should (equal (car messages) "n| 1. 你"))
        (should (assoc "ime-preedit" commands))
        ;; Type 'i'
        (chromel-ime--handle-key '(:seq 2 :keyCode 34 :modifiers 0 :text "i" :unmodified "i"
                                   :shift :false :control :false :meta :false))
        (should (equal (cdr (assoc "ime-preedit" commands)) "你"))
        (should (equal (car messages) "ni| 1. 你"))
        ;; Press Space to commit
        (setq commands nil)
        (chromel-ime--handle-key '(:seq 3 :keyCode 49 :modifiers 0 :text " " :unmodified " "
                                   :shift :false :control :false :meta :false))
        (should-not chromel-ime--composing)
        (should (equal (cdr (assoc "ime-commit" commands)) "你"))
        (should (equal (car messages) ""))
        (let ((state (json-parse-string (cdr (assoc "ime-state" commands)) :object-type 'plist)))
          (should (eq :false (plist-get state :composing)))
          (should (= 3 (plist-get state :ack))))))))

(ert-deftest chromel-ime-escape-cancels-composition-without-unfocusing ()
  "Escape cancels active composition while staying focused, and unfocuses when idle."
  (let ((chromel--pages (make-hash-table :test #'eql))
        (chromel--tabs nil)
        (chromel--session-inhibit t)
        commands messages cleared released
        (composing t))
    (with-temp-buffer
      (chromel-mode)
      (setq chromel--id 11
            chromel-ime--enabled t
            chromel-ime--composing t)
      (puthash 11 (current-buffer) chromel--pages)
      (cl-letf (((symbol-function 'chromel--native-command)
                 (lambda (_id action arg) (push (cons action arg) commands)))
                ((symbol-function 'chromel-ime--display-minibuffer)
                 (lambda (msg) (push msg messages)))
                ((symbol-function 'chromel--release-focus)
                 (lambda () (setq released t)))
                ((symbol-function 'chromel-ime--rime-ready-p) (lambda () t))
                ((symbol-function 'chromel-ime--rime-composing-p) (lambda (&optional _) composing))
                ((symbol-function 'rime-lib-clear-composition)
                 (lambda () (setq cleared t composing nil))))
        ;; First Escape cancels composition without releasing focus.
        (chromel-ime--handle-key '(:seq 4 :keyCode 53 :modifiers 0 :text "\x1b" :unmodified "\x1b"
                                   :shift :false :control :false :meta :false))
        (should cleared)
        (should-not released)
        (should-not chromel-ime--composing)
        (should (equal (cdr (assoc "ime-preedit" commands)) ""))
        (should (equal (car messages) ""))
        ;; Second Escape (when idle) releases focus back to Emacs.
        (chromel-ime--handle-key '(:seq 5 :keyCode 53 :modifiers 0 :text "\x1b" :unmodified "\x1b"
                                   :shift :false :control :false :meta :false))
        (should released)))))

(ert-deftest chromel-ime-return-and-passthrough-when-idle ()
  "Return commits raw input when composing, and forwards to Chromium when idle."
  (let ((chromel--pages (make-hash-table :test #'eql))
        (chromel--tabs nil)
        (chromel--session-inhibit t)
        (rime-return-insert-raw t)
        commands
        (composing t))
    (with-temp-buffer
      (chromel-mode)
      (setq chromel--id 12
            chromel-ime--enabled t
            chromel-ime--composing t)
      (puthash 12 (current-buffer) chromel--pages)
      (cl-letf (((symbol-function 'chromel--native-command)
                 (lambda (_id action arg) (push (cons action arg) commands)))
                ((symbol-function 'chromel-ime--display-minibuffer) #'ignore)
                ((symbol-function 'chromel-ime--rime-ready-p) (lambda () t))
                ((symbol-function 'chromel-ime--rime-composing-p) (lambda (&optional _) composing))
                ((symbol-function 'rime-lib-get-context) (lambda () nil))
                ((symbol-function 'rime-lib-get-input) (lambda () "emacs"))
                ((symbol-function 'rime-lib-clear-composition) (lambda () (setq composing nil))))
        ;; Return while composing commits raw input "emacs".
        (chromel-ime--handle-key '(:seq 1 :keyCode 36 :modifiers 0 :text "\r" :unmodified "\r"
                                   :shift :false :control :false :meta :false))
        (should (equal (cdr (assoc "ime-commit" commands)) "emacs"))
        ;; Return when idle forwards the Return key to Chromium.
        (setq commands nil)
        (chromel-ime--handle-key '(:seq 2 :keyCode 36 :modifiers 0 :text "\r" :unmodified "\r"
                                   :shift :false :control :false :meta :false))
        (should (assoc "ime-forward-key" commands))
        (should-not (assoc "ime-commit" commands))))))

(ert-deftest chromel-ime-input-method-hooks-sync-native-and-timer ()
  "Activating/deactivating rime syncs native `ime-enabled' and timer interval."
  (let ((chromel--pages (make-hash-table :test #'eql))
        (chromel--tabs nil)
        (chromel--session-inhibit t)
        commands)
    (with-temp-buffer
      (chromel-mode)
      (setq chromel--id 15)
      (push (current-buffer) chromel--tabs)
      (puthash 15 (current-buffer) chromel--pages)
      (cl-letf (((symbol-function 'chromel--native-command)
                 (lambda (_id action arg) (push (cons action arg) commands))))
        (let ((current-input-method "rime"))
          (chromel-ime--on-input-method-activate))
        (should chromel-ime--enabled)
        (should (equal (car commands) '("ime-enabled" . "1")))
        (should (eql (chromel--desired-timer-interval) chromel-ime-tick-interval))
        (let ((current-input-method nil))
          (chromel-ime--on-input-method-deactivate))
        (should-not chromel-ime--enabled)
        (should (equal (car commands) '("ime-enabled" . "0")))
        (should (eql (chromel--desired-timer-interval) 0.02))))))

(ert-deftest chromel-ime-shift-tap-does-not-leak-global-ascii-mode ()
  "Bare Shift tap is ignored by default and cancel always resets Rime ascii_mode."
  (let ((chromel--pages (make-hash-table :test #'eql))
        (chromel--tabs nil)
        (chromel--session-inhibit t)
        (ascii nil)
        toggled commands)
    (with-temp-buffer
      (chromel-mode)
      (setq chromel--id 16
            chromel-ime--enabled t)
      (puthash 16 (current-buffer) chromel--pages)
      (cl-letf (((symbol-function 'chromel--native-command)
                 (lambda (_id action arg) (push (cons action arg) commands)))
                ((symbol-function 'chromel-ime--display-minibuffer) #'ignore)
                ((symbol-function 'chromel-ime--rime-ready-p) (lambda () t))
                ((symbol-function 'rime--inline-ascii)
                 (lambda () (setq toggled t ascii (not ascii))))
                ((symbol-function 'rime--ascii-mode-p) (lambda () ascii))
                ((symbol-function 'rime-lib-set-option)
                 (lambda (opt val) (when (equal opt "ascii_mode") (setq ascii val))))
                ((symbol-function 'rime-lib-clear-composition) #'ignore)
                ((symbol-function 'rime-lib-get-commit) (lambda () nil))
                ((symbol-function 'rime-lib-get-context) (lambda () nil))
                ((symbol-function 'rime--has-composition) (lambda (_) nil)))
        ;; Default nil: bare Left Shift tap does not flip global ascii_mode.
        (chromel-ime--handle-inline-ascii '(:seq 1))
        (should-not toggled)
        (should-not ascii)
        ;; Even when explicitly enabled, unfocus/cancel resets global ascii_mode.
        (let ((chromel-ime-shift-toggle-ascii t))
          (chromel-ime--handle-inline-ascii '(:seq 2))
          (should ascii)
          (chromel-ime--handle-cancel)
          (should-not ascii))))))

(ert-deftest chromel-ime-missing-rime-event-does-not-abort-event-pump ()
  "An `ime-toggle' event without `emacs-rime' reports a message instead of signaling."
  (let ((chromel--pages (make-hash-table :test #'eql))
        (chromel--tabs nil)
        (chromel--session-inhibit t)
        (chromel-ime-default-input-method "rime")
        reported)
    (with-temp-buffer
      (chromel-mode)
      (setq chromel--id 18)
      (puthash 18 (current-buffer) chromel--pages)
      (cl-letf (((symbol-function 'require)
                 (lambda (feat &optional _file noerror)
                   (if (eq feat 'rime)
                       (unless noerror (error "Missing rime"))
                     t)))
                ((symbol-function 'message)
                 (lambda (fmt &rest args) (setq reported (apply #'format fmt args)))))
        (chromel--handle-event '(:id 18 :type "ime-toggle" :value ""))
        (should-not chromel-ime--enabled)
        (should (string-match-p "emacs-rime" (or reported "")))))))

(provide 'chromel-ime-test)

;;; chromel-ime-test.el ends here
