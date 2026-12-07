;;; gui-ime.el --- Verify real Cocoa/CEF in-place Emacs IME in GUI Emacs -*- lexical-binding: t; -*-
(require 'chromel)
(setq chromel-data-directory (file-name-as-directory (getenv "CHROMEL_TEST_PROFILE")))

(defvar chromel-test--buffer nil)
(defvar chromel-test--deadline (+ (float-time) 35))
(defvar chromel-test--phase 'loading)
(defvar chromel-test--step-at 0)
(defvar chromel-test--mock-input "")
(defvar chromel-test--mock-commit nil)
(defvar chromel-test--last-minibuffer "")

(defun chromel-test--finish (success description)
  (with-temp-file (getenv "CHROMEL_TEST_RESULT")
    (insert (if success "PASS: " "FAIL: ") description "\n"))
  (kill-emacs (if success 0 1)))

(defun chromel-test--assert (value message)
  (unless value (error "%s" message)))

(defun chromel-test--send-ime-key (key-code modifiers text unmodified)
  (chromel--command
   "test-ime-key"
   (chromel--json (list :keyCode key-code :modifiers modifiers
                        :text text :unmodified unmodified))))

(defun chromel-test--input-value ()
  (chromel--eval "JSON.stringify(document.querySelector('input')?.value ?? '')"))

;; Lightweight deterministic Rime mock so the GUI test runs under `emacs -Q'
;; while exercising real Cocoa NSEvent interception, NSTextInputClient marked
;; text + commit, Escape cancellation, and unhandled key passthrough.
(defun chromel-test--install-mock-rime ()
  (provide 'rime)
  (fset 'chromel-ime--rime-ready-p (lambda () t))
  (fset 'chromel-ime--display-minibuffer
        (lambda (msg) (setq chromel-test--last-minibuffer (or msg ""))))
  (fset 'rime-activate
        (lambda (_name)
          (setq-local deactivate-current-input-method-function
                      (lambda () (setq current-input-method nil)))))
  (register-input-method "rime" "UTF-8" 'rime-activate "ㄓ")
  (setq default-input-method "rime")
  (fset 'rime-lib-process-key
        (lambda (code _mask)
          (cond
           ((and (>= code ?a) (<= code ?z))
            (setq chromel-test--mock-input
                  (concat chromel-test--mock-input (char-to-string code))
                  chromel-test--mock-commit nil)
            t)
           ((= code 32)
            (setq chromel-test--mock-commit
                  (if (equal chromel-test--mock-input "ni") "你" chromel-test--mock-input)
                  chromel-test--mock-input "")
            t)
           ((= code #xff08)
            (when (> (length chromel-test--mock-input) 0)
              (setq chromel-test--mock-input
                    (substring chromel-test--mock-input 0 -1))
              t))
           (t nil))))
  (fset 'rime-lib-get-commit (lambda () chromel-test--mock-commit))
  (fset 'rime-lib-get-input (lambda () chromel-test--mock-input))
  (fset 'rime-lib-clear-composition
        (lambda () (setq chromel-test--mock-input "" chromel-test--mock-commit nil)))
  (fset 'rime-lib-get-context
        (lambda ()
          (if (string-empty-p chromel-test--mock-input)
              '((composition (length . 0)))
            `((composition (length . ,(length chromel-test--mock-input))
                           (preedit . ,chromel-test--mock-input))
              (commit-text-preview . ,(if (equal chromel-test--mock-input "ni")
                                          "你"
                                        chromel-test--mock-input))))))
  (fset 'rime--has-composition
        (lambda (ctx) (> (alist-get 'length (alist-get 'composition ctx) 0) 0)))
  (fset 'rime--current-preedit
        (lambda ()
          (if (equal chromel-test--mock-input "ni") "你" chromel-test--mock-input)))
  (fset 'rime--build-candidate-content
        (lambda ()
          (if (string-empty-p chromel-test--mock-input)
              ""
            (format "%s| 1. 你" chromel-test--mock-input)))))

(defun chromel-test--step ()
  (condition-case err
      (progn
        (when (> (float-time) chromel-test--deadline)
          (error "Timed out in phase %s (input=%S mb=%S)"
                 chromel-test--phase
                 (ignore-errors (with-current-buffer chromel-test--buffer (chromel-test--input-value)))
                 chromel-test--last-minibuffer))
        (with-current-buffer chromel-test--buffer
          (pcase chromel-test--phase
            ('loading
             (when (equal chromel--title (getenv "CHROMEL_TEST_EXPECT_TITLE"))
               (chromel--command "test-activate")
               (chromel--command "javascript"
                                 "(()=>{const i=document.querySelector('input');i.value='';i.focus();})();")
               (setq chromel-test--phase 'wait-input-focus)))
            ('wait-input-focus
             (let ((state (json-parse-string (chromel--native-inspect chromel--id)
                                             :object-type 'plist)))
               (when (and (eq t (plist-get state :focused))
                          (eq t (plist-get state :inputControl)))
                 ;; Toggle Emacs IME via real Control-\ (keyCode 42, Control = 1<<18 = 262144).
                 (chromel-test--send-ime-key 42 262144 "\x1c" "\\")
                 (setq chromel-test--phase 'wait-ime-enabled))))
            ('wait-ime-enabled
             (let ((state (json-parse-string (chromel--native-inspect chromel--id)
                                             :object-type 'plist)))
               (when (and chromel-ime--enabled (eq t (plist-get state :imeEnabled)))
                 ;; Type 'n' and 'i' through real Cocoa NSEvent dispatch.
                 (chromel-test--send-ime-key 45 0 "n" "n")
                 (chromel-test--send-ime-key 34 0 "i" "i")
                 (setq chromel-test--phase 'wait-composing))))
            ('wait-composing
             (when (and chromel-ime--composing
                        (equal chromel-test--last-minibuffer "ni| 1. 你"))
               ;; Press Space to commit "你" via NSTextInputClient.
               (chromel-test--send-ime-key 49 0 " " " ")
               (setq chromel-test--step-at (float-time)
                     chromel-test--phase 'wait-commit)))
            ('wait-commit
             (when (and (not chromel-ime--composing)
                        (> (- (float-time) chromel-test--step-at) 0.15))
               (chromel-test--assert (equal (chromel-test--input-value) "你")
                                     (format "Expected committed text \"你\", got %S"
                                             (chromel-test--input-value)))
               (chromel-test--assert (equal chromel-test--last-minibuffer "")
                                     "Minibuffer candidate was not cleared after commit")
               ;; Start another composition, then press Escape to cancel WITHOUT unfocusing.
               (chromel-test--send-ime-key 45 0 "n" "n")
               (setq chromel-test--phase 'wait-second-compose)))
            ('wait-second-compose
             (when chromel-ime--composing
               (chromel-test--send-ime-key 53 0 "\x1b" "\x1b")
               (setq chromel-test--step-at (float-time)
                     chromel-test--phase 'wait-cancel)))
            ('wait-cancel
             (when (and (not chromel-ime--composing)
                        (> (- (float-time) chromel-test--step-at) 0.15))
               (let ((state (json-parse-string (chromel--native-inspect chromel--id)
                                               :object-type 'plist)))
                 (chromel-test--assert (eq t (plist-get state :focused))
                                       "Escape during composition should keep focus in input")
                 (chromel-test--assert (equal (chromel-test--input-value) "你")
                                       (format "Expected input to stay \"你\" after cancel, got %S"
                                               (chromel-test--input-value))))
               ;; Backspace when idle should pass straight through to Chromium and delete "你".
               (chromel-test--send-ime-key 51 0 "\177" "\177")
               (setq chromel-test--step-at (float-time)
                     chromel-test--phase 'wait-backspace)))
            ('wait-backspace
             (when (> (- (float-time) chromel-test--step-at) 0.15)
               (chromel-test--assert (equal (chromel-test--input-value) "")
                                     (format "Expected Backspace to clear input, got %S"
                                             (chromel-test--input-value)))
               ;; Toggle IME off via C-\ and verify plain keystroke goes directly to Chromium.
               (chromel-test--send-ime-key 42 262144 "\x1c" "\\")
               (setq chromel-test--phase 'wait-ime-disabled)))
            ('wait-ime-disabled
             (let ((state (json-parse-string (chromel--native-inspect chromel--id)
                                             :object-type 'plist)))
               (when (and (not chromel-ime--enabled)
                          (eq :false (plist-get state :imeEnabled)))
                 (chromel-test--send-ime-key 0 0 "a" "a")
                 (setq chromel-test--step-at (float-time)
                       chromel-test--phase 'wait-plain-key))))
            ('wait-plain-key
             (when (> (- (float-time) chromel-test--step-at) 0.15)
               (chromel-test--assert (equal (chromel-test--input-value) "a")
                                     (format "Expected plain key \"a\" after IME off, got %S"
                                             (chromel-test--input-value)))
               (chromel-test--finish
                t "In-place Emacs IME toggle, preedit, minibuffer candidates, commit, Escape cancel, Backspace passthrough"))))))
    (error (chromel-test--finish nil (error-message-string err)))))

(run-at-time
 1 nil
 (lambda ()
   (condition-case err
       (progn
         (chromel-test--install-mock-rime)
         (setq chromel-test--buffer (chromel (getenv "CHROMEL_TEST_URL")))
         (run-at-time 0.1 0.1 #'chromel-test--step))
     (error (chromel-test--finish nil (error-message-string err))))))
