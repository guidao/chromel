;;; chromel-ime.el --- In-place Emacs input method bridge for Chromel -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Lets Emacs's `emacs-rime' input method type directly into focused web page
;; inputs inside Chromel, displaying candidates in the minibuffer / echo area
;; and committing text natively via Cocoa NSTextInputClient.
;;
;; Press `C-\' inside a Chromel page (or in Emacs command mode) to toggle the
;; Emacs input method for the current browser buffer.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defvar chromel--id)
(defvar chromel--initialized)
(defvar rime-return-insert-raw)

(declare-function chromel--buffers "chromel" ())
(declare-function chromel--json "chromel" (object))
(declare-function chromel--native-command "chromel-module" (id action argument))
(declare-function chromel--release-focus "chromel" ())
(declare-function chromel--update-timer-interval "chromel" ())

(declare-function rime-activate "rime" (name))
(declare-function rime--rime-lib-module-ready-p "rime" ())
(declare-function rime--has-composition "rime" (context))
(declare-function rime--build-candidate-content "rime" ())
(declare-function rime--current-preedit "rime" ())
(declare-function rime--inline-ascii "rime" ())
(declare-function rime--ascii-mode-p "rime" ())
(declare-function rime-lib-process-key "librime-emacs" (code mask))
(declare-function rime-lib-get-context "librime-emacs" ())
(declare-function rime-lib-get-commit "librime-emacs" ())
(declare-function rime-lib-get-input "librime-emacs" ())
(declare-function rime-lib-clear-composition "librime-emacs" ())
(declare-function rime-lib-set-option "librime-emacs" (option value))

(defgroup chromel-ime nil
  "In-place Emacs input method support for Chromel."
  :group 'chromel
  :prefix "chromel-ime-")

(defcustom chromel-ime-inline-preedit t
  "When non-nil, show underlined preedit text inline in the focused web input."
  :type 'boolean
  :group 'chromel-ime)

(defcustom chromel-ime-tick-interval 0.008
  "Event pump interval in seconds while Emacs IME is enabled on a Chromel tab."
  :type 'number
  :group 'chromel-ime)

(defcustom chromel-ime-default-input-method nil
  "Emacs input method activated by `chromel-ime-toggle'.
When nil, fall back to `default-input-method' (or \"rime\")."
  :type '(choice (const :tag "Use default-input-method" nil)
                 (string :tag "Input method name"))
  :group 'chromel-ime)

(defcustom chromel-ime-shift-toggle-ascii nil
  "When non-nil, tapping Left Shift inside a Chromel input toggles Rime ASCII mode.
Disabled by default because librime shares a global session across Emacs
buffers and accidental Shift taps can otherwise leave Rime in ASCII mode.
Use `C-\\' (`chromel-ime-toggle') to switch between Chinese and English."
  :type 'boolean
  :group 'chromel-ime)

(defvar-local chromel-ime--enabled nil
  "Non-nil when Emacs IME routing is active for this Chromel buffer.")

(defvar-local chromel-ime--composing nil
  "Non-nil when this Chromel buffer currently has an active IME composition.")

(defvar-local chromel-ime--last-synced nil
  "Last native `ime-enabled' value synced for this buffer.")

;;; Minibuffer / Echo-Area Display

(defun chromel-ime--display-minibuffer (content)
  "Display candidate CONTENT in the echo area without logging to *Messages*."
  (unless (active-minibuffer-window)
    (let ((message-log-max nil))
      (if (and (stringp content) (not (string-empty-p content)))
          (message "%s" content)
        (message nil)))))

(defun chromel-ime--candidate-display-string (context)
  "Return formatted candidate text for Rime CONTEXT, or preedit fallback."
  (let ((menu (if (fboundp 'rime--build-candidate-content)
                  (or (rime--build-candidate-content) "")
                "")))
    (if (not (string-empty-p menu))
        menu
      (when-let* ((comp (alist-get 'composition context))
                  (preedit (alist-get 'preedit comp))
                  ((not (string-empty-p preedit))))
        (propertize preedit 'face (if (facep 'rime-code-face)
                                      'rime-code-face
                                    'font-lock-string-face))))))

;;; Native Bridge Helpers

(defun chromel-ime--send (action argument)
  "Send native IME ACTION with ARGUMENT for the current Chromel buffer."
  (when (and chromel--id (fboundp 'chromel--native-command))
    (chromel--native-command chromel--id action argument)))

(defun chromel-ime--send-state (composing seq)
  "Acknowledge IME key SEQ and update native COMPOSING flag."
  (setq chromel-ime--composing (and composing t))
  (chromel-ime--send
   "ime-state"
   (chromel--json (list :composing (if composing t :false)
                        :ack (or seq 0)))))

(defun chromel-ime--send-preedit (text)
  "Update inline preedit TEXT in the focused web input."
  (chromel-ime--send "ime-preedit" (or text "")))

(defun chromel-ime--send-commit (text)
  "Commit TEXT directly into the focused web input."
  (when (and (stringp text) (not (string-empty-p text)))
    (chromel-ime--send "ime-commit" text)))

(defun chromel-ime--forward-key (key-code modifiers text unmodified)
  "Forward an unhandled macOS key event back to Chromium."
  (chromel-ime--send
   "ime-forward-key"
   (chromel--json (list :keyCode key-code
                        :modifiers modifiers
                        :text (or text "")
                        :unmodified (or unmodified "")))))

;;; Rime Backend Helpers

(defun chromel-ime--rime-ready-p ()
  "Return non-nil when `emacs-rime' and its librime module are ready."
  (and (featurep 'rime)
       (fboundp 'rime--rime-lib-module-ready-p)
       (rime--rime-lib-module-ready-p)))

(defun chromel-ime--rime-composing-p (&optional context)
  "Return non-nil when Rime currently has an active composition."
  (when (chromel-ime--rime-ready-p)
    (let ((ctx (or context (rime-lib-get-context))))
      (and ctx (rime--has-composition ctx)))))

(defun chromel-ime--target-input-method ()
  "Return the input method name to activate for Chromel."
  (or chromel-ime-default-input-method
      default-input-method
      "rime"))

(defun chromel-ime-any-enabled-p ()
  "Return non-nil if any live Chromel buffer currently has Emacs IME enabled."
  (when (fboundp 'chromel--buffers)
    (cl-some (lambda (buf)
               (and (buffer-live-p buf)
                    (buffer-local-value 'chromel-ime--enabled buf)))
             (chromel--buffers))))

(defun chromel-ime--sync-native (&optional force)
  "Synchronize buffer-local `chromel-ime--enabled' to the native page.
When FORCE is non-nil, always send even if unchanged."
  (when chromel--id
    (let ((val (if chromel-ime--enabled "1" "0")))
      (when (or force (not (equal val chromel-ime--last-synced)))
        (chromel-ime--send "ime-enabled" val)
        (setq chromel-ime--last-synced val)))))

(defun chromel-ime--reset-ascii-mode ()
  "Ensure Rime's global `ascii_mode' option is not left enabled for other buffers."
  (when (and (chromel-ime--rime-ready-p)
             (fboundp 'rime-lib-set-option)
             (fboundp 'rime--ascii-mode-p)
             (rime--ascii-mode-p))
    (ignore-errors (rime-lib-set-option "ascii_mode" nil))))

(defun chromel-ime--cancel-composition (&optional clear-native)
  "Cancel any active Rime composition and clear the minibuffer display.
When CLEAR-NATIVE is non-nil, also clear inline marked text in the page."
  (when (chromel-ime--rime-ready-p)
    (ignore-errors (rime-lib-clear-composition)))
  (chromel-ime--reset-ascii-mode)
  (when (and clear-native chromel-ime--composing)
    (ignore-errors (chromel-ime--send-preedit "")))
  (when chromel-ime--composing
    (setq chromel-ime--composing nil)
    (chromel-ime--display-minibuffer "")))

;;; Keysym Translation

(defun chromel-ime--translate-key (key-code text unmodified shift control meta)
  "Translate macOS key fields into a Rime (KEYSYM . MASK) cons, or nil."
  (let* ((mask (+ (if shift 1 0)
                  (if control 4 0)
                  (if meta 8 0)))
         (special (pcase key-code
                    (51 #xff08)  ; Backspace
                    (48 #xff09)  ; Tab
                    (36 #xff0d)  ; Return
                    (76 #xff0d)  ; Keypad Enter
                    (53 #xff1b)  ; Escape
                    (115 #xff50) ; Home
                    (123 #xff51) ; Left
                    (126 #xff52) ; Up
                    (124 #xff53) ; Right
                    (125 #xff54) ; Down
                    (116 #xff55) ; PageUp
                    (121 #xff56) ; PageDown
                    (119 #xff57) ; End
                    (117 #xffff) ; Forward Delete
                    (_ nil))))
    (cond
     (special
      (cons special (if (memq key-code '(48 36 76)) mask 0)))
     ((and control (stringp unmodified) (= (length unmodified) 1))
      (let ((ch (aref (downcase unmodified) 0)))
        (when (and (>= ch 32) (<= ch 126))
          (cons ch mask))))
     ((and (not control) (not meta) (stringp text) (= (length text) 1))
      (let ((ch (aref text 0)))
        (when (and (>= ch 32) (<= ch 126))
          (cons ch 0))))
     (t nil))))

;;; Native Event Handlers

(defun chromel-ime--handle-key (payload)
  "Process an intercepted `ime-key' PAYLOAD plist through Rime."
  (let* ((seq (or (plist-get payload :seq) 0))
         (key-code (plist-get payload :keyCode))
         (modifiers (or (plist-get payload :modifiers) 0))
         (text (or (plist-get payload :text) ""))
         (unmodified (or (plist-get payload :unmodified) ""))
         (shift (eq t (plist-get payload :shift)))
         (control (eq t (plist-get payload :control)))
         (meta (eq t (plist-get payload :meta))))
    (if (not (and chromel-ime--enabled (chromel-ime--rime-ready-p)))
        (progn
          (chromel-ime--forward-key key-code modifiers text unmodified)
          (chromel-ime--send-state nil seq))
      (let* ((was-composing (chromel-ime--rime-composing-p))
             (is-escape (or (eql key-code 53)
                            (and control (equal (downcase unmodified) "g"))))
             (is-return (and (not control) (not meta) (memq key-code '(36 76))))
             (is-printable (and (not control) (not meta)
                                (= (length text) 1)
                                (<= 33 (aref text 0) 126))))
        (cond
         ;; Escape / C-g cancels active composition without leaving the input.
         (is-escape
          (if was-composing
              (progn
                (rime-lib-clear-composition)
                (chromel-ime--send-preedit "")
                (chromel-ime--display-minibuffer "")
                (chromel-ime--send-state nil seq))
            (chromel-ime--display-minibuffer "")
            (chromel-ime--send-state nil seq)
            (when (fboundp 'chromel--release-focus)
              (chromel--release-focus))))
         ;; Return commits raw input (or preview) while composing, else forwards.
         (is-return
          (if was-composing
              (let* ((context (rime-lib-get-context))
                     (commit-text
                      (cond
                       (shift
                        (alist-get 'preedit (alist-get 'composition context)))
                       ((bound-and-true-p rime-return-insert-raw)
                        (rime-lib-get-input))
                       (t
                        (alist-get 'commit-text-preview context)))))
                (rime-lib-clear-composition)
                (if (and (stringp commit-text) (not (string-empty-p commit-text)))
                    (chromel-ime--send-commit commit-text)
                  (chromel-ime--send-preedit ""))
                (chromel-ime--display-minibuffer "")
                (chromel-ime--send-state nil seq))
            (chromel-ime--forward-key key-code modifiers text unmodified)
            (chromel-ime--send-state nil seq)))
         ;; Non-printable or Space arriving when not composing: forward cleanly.
         ((and (not was-composing) (not is-printable))
          (chromel-ime--forward-key key-code modifiers text unmodified)
          (chromel-ime--send-state nil seq))
         ;; Normal Rime key processing.
         (t
          (let ((translated (chromel-ime--translate-key
                             key-code text unmodified shift control meta)))
            (if (not translated)
                (progn
                  (chromel-ime--forward-key key-code modifiers text unmodified)
                  (chromel-ime--send-state (chromel-ime--rime-composing-p) seq))
              (let* ((handled (rime-lib-process-key (car translated) (cdr translated)))
                     (commit (rime-lib-get-commit))
                     (context (rime-lib-get-context))
                     (composing (and context (rime--has-composition context)))
                     (has-commit (and (stringp commit) (not (string-empty-p commit)))))
                (cond
                 (has-commit
                  (chromel-ime--send-commit commit)
                  (if composing
                      (progn
                        (when chromel-ime-inline-preedit
                          (chromel-ime--send-preedit (or (rime--current-preedit) "")))
                        (chromel-ime--display-minibuffer
                         (chromel-ime--candidate-display-string context)))
                    (chromel-ime--display-minibuffer "")))
                 (handled
                  (if composing
                      (progn
                        (when chromel-ime-inline-preedit
                          (chromel-ime--send-preedit (or (rime--current-preedit) "")))
                        (chromel-ime--display-minibuffer
                         (chromel-ime--candidate-display-string context)))
                    (chromel-ime--send-preedit "")
                    (chromel-ime--display-minibuffer "")))
                 (t
                  (if (and (not composing) (not control) (not meta)
                           (= (length text) 1) (<= 32 (aref text 0) 126))
                      (chromel-ime--send-commit text)
                    (chromel-ime--forward-key key-code modifiers text unmodified))))
                (chromel-ime--send-state composing seq))))))))))

(defun chromel-ime--handle-inline-ascii (payload)
  "Handle a bare Left Shift tap (`ime-inline-ascii') event PAYLOAD."
  (let ((seq (or (plist-get payload :seq) 0)))
    (if (not (and chromel-ime-shift-toggle-ascii
                  chromel-ime--enabled
                  (chromel-ime--rime-ready-p)))
        (chromel-ime--send-state chromel-ime--composing seq)
      (when (fboundp 'rime--inline-ascii)
        (rime--inline-ascii))
      (let* ((commit (rime-lib-get-commit))
             (has-commit (and (stringp commit) (not (string-empty-p commit))))
             (context (rime-lib-get-context))
             (composing (and context (rime--has-composition context))))
        (when has-commit
          (chromel-ime--send-commit commit))
        (if composing
            (progn
              (when chromel-ime-inline-preedit
                (chromel-ime--send-preedit (or (rime--current-preedit) "")))
              (chromel-ime--display-minibuffer
               (chromel-ime--candidate-display-string context)))
          (unless has-commit
            (chromel-ime--send-preedit ""))
          (chromel-ime--display-minibuffer
           (if (and (fboundp 'rime--ascii-mode-p) (rime--ascii-mode-p))
               "Rime: ASCII"
             "Rime: 中文")))
        (chromel-ime--send-state composing seq)))))

(defun chromel-ime--handle-cancel ()
  "Handle native `ime-cancel' (blur / click away / unfocus)."
  (chromel-ime--cancel-composition nil))

;;; Input Method Lifecycle & Interactive Toggle

(defun chromel-ime--on-input-method-activate ()
  "Synchronize Emacs input method activation with the Chromel page."
  (when (derived-mode-p 'chromel-mode)
    (let ((supported (equal current-input-method "rime")))
      (setq chromel-ime--enabled supported)
      (when supported
        (chromel-ime--reset-ascii-mode))
      (chromel-ime--sync-native t)
      (when (fboundp 'chromel--update-timer-interval)
        (chromel--update-timer-interval))
      (force-mode-line-update))))

(defun chromel-ime--on-input-method-deactivate ()
  "Synchronize Emacs input method deactivation with the Chromel page."
  (when (derived-mode-p 'chromel-mode)
    (chromel-ime--cancel-composition t)
    (setq chromel-ime--enabled nil)
    (chromel-ime--sync-native t)
    (when (fboundp 'chromel--update-timer-interval)
      (chromel--update-timer-interval))
    (force-mode-line-update)))

;;;###autoload
(defun chromel-ime-toggle ()
  "Toggle Emacs input method (`emacs-rime') for the current Chromel buffer."
  (interactive)
  (unless (derived-mode-p 'chromel-mode)
    (user-error "This is not a Chromel buffer"))
  (if current-input-method
      (progn
        (deactivate-input-method)
        (chromel-ime--display-minibuffer "Chromel IME: off"))
    (let ((method (chromel-ime--target-input-method)))
      (when (equal method "rime")
        (unless (require 'rime nil t)
          (user-error "Chromel IME requires `emacs-rime' (rime.el)")))
      (unless (equal method "rime")
        (user-error "Chromel in-place IME currently supports `rime' (got %S)" method))
      (activate-input-method method)
      (chromel-ime--display-minibuffer
       (format "Chromel IME: %s" (or current-input-method-title method))))))

(defun chromel-ime-setup-buffer ()
  "Install Chromel IME hooks for the current browser buffer."
  (add-hook 'input-method-activate-hook #'chromel-ime--on-input-method-activate nil t)
  (add-hook 'input-method-deactivate-hook #'chromel-ime--on-input-method-deactivate nil t)
  (setq chromel-ime--enabled (equal current-input-method "rime")
        chromel-ime--composing nil
        chromel-ime--last-synced nil)
  (chromel-ime--sync-native))

(defun chromel-ime-teardown-buffer ()
  "Clean up Chromel IME state when closing or leaving `chromel-mode'."
  (chromel-ime--cancel-composition nil)
  (setq chromel-ime--enabled nil
        chromel-ime--last-synced nil)
  (remove-hook 'input-method-activate-hook #'chromel-ime--on-input-method-activate t)
  (remove-hook 'input-method-deactivate-hook #'chromel-ime--on-input-method-deactivate t)
  (when (fboundp 'chromel--update-timer-interval)
    (chromel--update-timer-interval)))

(defun chromel-ime--apply-all-buffers ()
  "Install Chromel IME hooks on all existing live `chromel-mode' buffers."
  (dolist (buffer (buffer-list))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when (derived-mode-p 'chromel-mode)
          (chromel-ime-setup-buffer))))))

(chromel-ime--apply-all-buffers)

(provide 'chromel-ime)

;;; chromel-ime.el ends here
