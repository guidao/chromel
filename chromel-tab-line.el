;;; chromel-tab-line.el --- Rex-inspired tab-line browser switcher -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Window-local tab-line for Chromel browser buffers.
;; Renders rounded SVG pill tabs on graphic displays (with a clean flat
;; text fallback on terminals), showing live page status indicators,
;; hover URL previews, close buttons, and quick keyboard/mouse switching.

;;; Code:

(require 'cl-lib)
(require 'face-remap)
(require 'seq)
(require 'subr-x)
(require 'url-parse)

(defvar chromel--url)
(defvar chromel--title)
(defvar chromel--status)
(defvar chromel--pending)
(defvar chromel--activation-error)
(defvar chromel--find-active)
(defvar chromel--find-status)

(declare-function chromel--buffers "chromel" ())
(declare-function chromel--select-buffer "chromel" (buffer))
(declare-function chromel--release-focus "chromel" ())
(declare-function chromel-new-tab "chromel" ())

(defgroup chromel-tab-line nil
  "Tab-line bar for Chromel browser buffers."
  :group 'chromel
  :prefix "chromel-tab-line-")

(defvar chromel-tab-line--generation 0
  "Monotonic counter incremented whenever browser tab state changes.")

(defvar-local chromel-tab-line--face-cookies nil
  "Face-remap cookies installed for the Chromel tab line.")

(defcustom chromel-tab-line-enable t
  "When non-nil, show the Chromel tab line in browser buffers."
  :type 'boolean
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'chromel-tab-line--apply-all-buffers)
           (chromel-tab-line--apply-all-buffers)))
  :group 'chromel-tab-line)

(defcustom chromel-tab-line-style 'pill
  "Visual style for the Chromel tab line.
`pill' renders crisp rounded SVG pill tabs on graphic displays (falling
back to `flat' when SVG images are unavailable).  `flat' renders compact
flat text tabs."
  :type '(choice (const :tag "Rounded SVG pills (Rex style)" pill)
                 (const :tag "Minimal flat text" flat))
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'chromel-tab-line-refresh-faces)
           (chromel-tab-line-refresh-faces)))
  :group 'chromel-tab-line)

(defcustom chromel-tab-line-max-title-width 22
  "Maximum display width for a single tab title before truncation."
  :type 'integer
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'chromel-tab-line-refresh)
           (chromel-tab-line-refresh)))
  :group 'chromel-tab-line)

(defcustom chromel-tab-line-min-title-width 10
  "Minimum display width a tab title may shrink to before scrolling."
  :type 'integer
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'chromel-tab-line-refresh)
           (chromel-tab-line-refresh)))
  :group 'chromel-tab-line)

(defcustom chromel-tab-line-show-close-button t
  "Where to display the close (`×') button on browser tabs.
When t, show on all tabs; when `selected', show only on the active tab;
when nil, hide close buttons."
  :type '(choice (const :tag "All tabs" t)
                 (const :tag "Selected tab only" selected)
                 (const :tag "Hidden" nil))
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'chromel-tab-line-refresh)
           (chromel-tab-line-refresh)))
  :group 'chromel-tab-line)

(defcustom chromel-tab-line-show-new-button t
  "When non-nil, show a `+' button to open a new browser tab."
  :type 'boolean
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'chromel-tab-line-refresh)
           (chromel-tab-line-refresh)))
  :group 'chromel-tab-line)

(defcustom chromel-tab-line-show-numbers nil
  "When non-nil, prefix tabs with 1-based index numbers."
  :type 'boolean
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'chromel-tab-line-refresh)
           (chromel-tab-line-refresh)))
  :group 'chromel-tab-line)

(defcustom chromel-tab-line-confirm-close nil
  "When non-nil, ask for confirmation before closing a tab from the tab line.
Closed tabs can always be restored with `chromel-reopen-closed-tab'."
  :type 'boolean
  :group 'chromel-tab-line)

(defcustom chromel-tab-line-cycle t
  "When non-nil, next/previous tab commands wrap around the ends."
  :type 'boolean
  :group 'chromel-tab-line)

(defcustom chromel-tab-line-new-tab-function #'chromel-new-tab
  "Command invoked when clicking the `+' new-tab button."
  :type 'function
  :group 'chromel-tab-line)

(defcustom chromel-tab-line-accent-color nil
  "Optional accent color for the active tab highlight.
When nil, derive automatically from the current theme."
  :type '(choice (const :tag "Auto from theme" nil)
                 (color :tag "Color"))
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'chromel-tab-line-refresh-faces)
           (chromel-tab-line-refresh-faces)))
  :group 'chromel-tab-line)

(defcustom chromel-tab-line-vertical-padding 5
  "Vertical padding in pixels for the flat tab line on graphic displays."
  :type 'integer
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'chromel-tab-line-refresh-faces)
           (chromel-tab-line-refresh-faces)))
  :group 'chromel-tab-line)

(defcustom chromel-tab-line-pill-height 26
  "Height in pixels of each rounded pill tab in `pill' style."
  :type 'integer
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'chromel-tab-line-refresh)
           (chromel-tab-line-refresh)))
  :group 'chromel-tab-line)

(defcustom chromel-tab-line-pill-radius 7
  "Corner radius in pixels of rounded pill tabs in `pill' style."
  :type 'integer
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'chromel-tab-line-refresh)
           (chromel-tab-line-refresh)))
  :group 'chromel-tab-line)

;;; Faces

(defface chromel-tab-line-bar
  '((t :inherit default :height 0.95 :box nil :underline nil :overline nil))
  "Base face for the Chromel tab-line bar."
  :group 'chromel-tab-line)

(defface chromel-tab-line-tab-current
  '((t :inherit chromel-tab-line-bar :weight semi-bold))
  "Face for the active browser tab."
  :group 'chromel-tab-line)

(defface chromel-tab-line-tab-inactive
  '((t :inherit chromel-tab-line-bar :weight normal))
  "Face for inactive browser tabs."
  :group 'chromel-tab-line)

(defface chromel-tab-line-tab-hover
  '((t :inherit chromel-tab-line-bar :weight normal))
  "Face for hovered browser tabs."
  :group 'chromel-tab-line)

(defface chromel-tab-line-separator
  '((t :inherit chromel-tab-line-bar :weight light))
  "Face for subtle vertical dividers between inactive flat tabs."
  :group 'chromel-tab-line)

(defface chromel-tab-line-close
  '((t :inherit shadow))
  "Foreground face for the tab close button."
  :group 'chromel-tab-line)

(defface chromel-tab-line-close-current-hover
  '((t :inherit (error chromel-tab-line-tab-current)))
  "Face for hovering the close button on the active tab."
  :group 'chromel-tab-line)

(defface chromel-tab-line-close-inactive-hover
  '((t :inherit (error chromel-tab-line-tab-hover)))
  "Face for hovering the close button on an inactive tab."
  :group 'chromel-tab-line)

(defface chromel-tab-line-new
  '((t :inherit chromel-tab-line-tab-inactive))
  "Face for the new-tab `+' button."
  :group 'chromel-tab-line)

(defface chromel-tab-line-new-hover
  '((t :inherit chromel-tab-line-tab-hover))
  "Face for hovering the new-tab `+' button."
  :group 'chromel-tab-line)

(defface chromel-tab-line-scroll
  '((t :inherit chromel-tab-line-tab-inactive))
  "Face for tab-line overflow scroll buttons."
  :group 'chromel-tab-line)

(defface chromel-tab-line-status-ready
  '((t :inherit shadow))
  "Foreground face for loaded browser tab status indicators."
  :group 'chromel-tab-line)

(defface chromel-tab-line-status-loading
  '((t :inherit font-lock-constant-face))
  "Foreground face for loading browser tab status indicators."
  :group 'chromel-tab-line)

(defface chromel-tab-line-status-pending
  '((t :inherit shadow))
  "Foreground face for deferred (not yet loaded) browser tabs."
  :group 'chromel-tab-line)

(defface chromel-tab-line-status-error
  '((t :inherit error))
  "Foreground face for browser tabs that failed to load."
  :group 'chromel-tab-line)

;;; Theme & Color Helpers

(defun chromel-tab-line--color-defined-p (color)
  "Return non-nil when COLOR is a defined color."
  (and (stringp color)
       (not (member color '("unspecified-fg" "unspecified-bg")))
       (ignore-errors
         (color-values color))))

(defun chromel-tab-line--default-background-color ()
  "Return the current default background color, or a safe fallback."
  (let ((background (face-background 'default nil t)))
    (if (chromel-tab-line--color-defined-p background)
        background
      "#000000")))

(defun chromel-tab-line--default-foreground-color ()
  "Return the current default foreground color, or a safe fallback."
  (let ((foreground (face-foreground 'default nil t)))
    (if (chromel-tab-line--color-defined-p foreground)
        foreground
      "#ffffff")))

(defun chromel-tab-line--theme-dark-p ()
  "Return non-nil when the current default background is dark."
  (pcase-let ((`(,red ,green ,blue)
               (color-values
                (chromel-tab-line--default-background-color))))
    (< (/ (+ red green blue) 3.0) (/ 65535.0 2))))

(defun chromel-tab-line--blend-colors (color1 color2 amount)
  "Blend COLOR1 toward COLOR2 by AMOUNT (0=color1, 1=color2)."
  (pcase-let ((`(,r1 ,g1 ,b1) (or (color-values color1) '(0 0 0)))
              (`(,r2 ,g2 ,b2) (or (color-values color2) '(0 0 0))))
    (format "#%02x%02x%02x"
            (round (/ (+ (* (- 1 amount) r1) (* amount r2)) 257.0))
            (round (/ (+ (* (- 1 amount) g1) (* amount g2)) 257.0))
            (round (/ (+ (* (- 1 amount) b1) (* amount b2)) 257.0)))))

(defun chromel-tab-line--use-svg-pills-p ()
  "Return non-nil when SVG rounded pill rendering should be used."
  (and (eq chromel-tab-line-style 'pill)
       (display-graphic-p)
       (image-type-available-p 'svg)))

(defun chromel-tab-line--background-luma (color)
  "Return normalized brightness [0.0..1.0] for COLOR."
  (pcase-let ((`(,r ,g ,b) (or (color-values color) '(0 0 0))))
    (/ (+ r g b) (* 3.0 65535.0))))

(defun chromel-tab-line--face-fg-hex (face fallback)
  "Resolve FACE's foreground as a hex color string, or FALLBACK."
  (let ((color (face-foreground face nil t)))
    (if (chromel-tab-line--color-defined-p color)
        (pcase-let ((`(,r ,g ,b) (color-values color)))
          (format "#%02x%02x%02x"
                  (round (/ r 257.0))
                  (round (/ g 257.0))
                  (round (/ b 257.0))))
      fallback)))

(defun chromel-tab-line--accent-color (dark-p)
  "Return the active tab accent color for DARK-P themes."
  (or (and (stringp chromel-tab-line-accent-color)
           (chromel-tab-line--color-defined-p chromel-tab-line-accent-color)
           chromel-tab-line-accent-color)
      (let ((kw-fg (face-foreground 'font-lock-keyword-face nil t)))
        (when (chromel-tab-line--color-defined-p kw-fg)
          (chromel-tab-line--face-fg-hex 'font-lock-keyword-face nil)))
      (if dark-p "#61AFEF" "#2563EB")))

(defun chromel-tab-line--palette ()
  "Compute theme-adaptive colors for the Chromel tab line."
  (let* ((bg (chromel-tab-line--default-background-color))
         (fg (chromel-tab-line--default-foreground-color))
         (header-bg (face-background 'header-line nil t))
         (has-header-bg (and (chromel-tab-line--color-defined-p header-bg)
                             (not (equal (color-values header-bg)
                                         (color-values bg)))))
         (dark-p (chromel-tab-line--theme-dark-p))
         (luma (chromel-tab-line--background-luma bg))
         ;; Harmonize bar background with `header-line' when it defines a
         ;; distinct toolbar chrome; otherwise carve a clean recessed trough.
         (bar-bg (cond
                  (has-header-bg header-bg)
                  ((and dark-p (< luma 0.08))
                   (chromel-tab-line--blend-colors bg fg 0.05))
                  (dark-p
                   (chromel-tab-line--blend-colors bg "#000000" 0.24))
                  (t
                   (chromel-tab-line--blend-colors bg fg 0.07))))
         ;; Elevated pill surface for active tab.
         (active-bg (cond
                     ((and dark-p (< luma 0.08))
                      (chromel-tab-line--blend-colors bg fg 0.14))
                     (dark-p
                      (chromel-tab-line--blend-colors bg fg 0.07))
                     (t
                      (chromel-tab-line--blend-colors bg "#ffffff" 0.85))))
         ;; Subtle recessed ghost pill fill for inactive tabs.
         (inactive-pill-bg
          (if dark-p
              (chromel-tab-line--blend-colors bar-bg fg 0.05)
            (chromel-tab-line--blend-colors bar-bg fg 0.035)))
         (hover-bg (chromel-tab-line--blend-colors
                    bar-bg fg (if dark-p 0.10 0.07)))
         (active-border (chromel-tab-line--blend-colors
                         active-bg fg (if dark-p 0.22 0.19)))
         (inactive-border (chromel-tab-line--blend-colors
                           bar-bg fg (if dark-p 0.08 0.06)))
         (muted-fg (chromel-tab-line--blend-colors
                    fg bar-bg (if dark-p 0.42 0.35)))
         (sep-fg (chromel-tab-line--blend-colors
                  bar-bg fg (if dark-p 0.18 0.16)))
         (close-active-fg (chromel-tab-line--blend-colors
                           fg active-bg (if dark-p 0.48 0.45)))
         (close-inactive-fg (chromel-tab-line--blend-colors
                             fg bar-bg (if dark-p 0.56 0.55)))
         (accent (chromel-tab-line--accent-color dark-p)))
    (list :dark-p dark-p
          :bar-bg bar-bg
          :active-bg active-bg
          :inactive-pill-bg inactive-pill-bg
          :hover-bg hover-bg
          :active-border active-border
          :inactive-border inactive-border
          :fg fg
          :muted-fg muted-fg
          :sep-fg sep-fg
          :close-active-fg close-active-fg
          :close-inactive-fg close-inactive-fg
          :accent accent)))

(defun chromel-tab-line--box (color)
  "Return a flat padding `:box' specification using COLOR."
  (let ((vpad (max 1 (or chromel-tab-line-vertical-padding 5))))
    `(:line-width (1 . ,vpad) :color ,color)))

(defun chromel-tab-line-refresh-faces (&rest _)
  "Refresh tab-line faces to match the current Emacs theme."
  (let* ((p (chromel-tab-line--palette))
         (pill-p (eq chromel-tab-line-style 'pill))
         (bar-bg (plist-get p :bar-bg))
         (active-bg (plist-get p :active-bg))
         (hover-bg (plist-get p :hover-bg))
         (fg (plist-get p :fg))
         (muted-fg (plist-get p :muted-fg))
         (sep-fg (plist-get p :sep-fg))
         (close-fg (plist-get p :close-inactive-fg))
         (accent (plist-get p :accent))
         (bar-box (if pill-p nil (chromel-tab-line--box bar-bg)))
         (active-box (if pill-p nil (chromel-tab-line--box active-bg)))
         (hover-box (if pill-p nil (chromel-tab-line--box hover-bg))))
    (face-spec-set
     'chromel-tab-line-bar
     `((((type graphic))
        :inherit default
        :height ,(if pill-p 1.0 0.95)
        :weight normal
        :slant normal
        :background ,bar-bg
        :foreground ,muted-fg
        :box ,bar-box
        :underline nil
        :overline nil)
       (t
        :inherit default
        :weight normal
        :slant normal
        :background ,bar-bg
        :foreground ,muted-fg
        :box nil
        :underline nil
        :overline nil)))
    (face-spec-set
     'chromel-tab-line-tab-current
     `((((type graphic))
        :inherit chromel-tab-line-bar
        :background ,active-bg
        :foreground ,fg
        :weight semi-bold
        :box ,active-box
        :underline ,(if pill-p nil `(:color ,accent :style line :position t)))
       (t
        :inherit chromel-tab-line-bar
        :background ,active-bg
        :foreground ,fg
        :weight bold
        :box nil
        :underline t)))
    (face-spec-set
     'chromel-tab-line-tab-inactive
     `((((type graphic))
        :inherit chromel-tab-line-bar
        :background ,bar-bg
        :foreground ,muted-fg
        :weight normal
        :box ,bar-box
        :underline nil)
       (t
        :inherit chromel-tab-line-bar
        :background ,bar-bg
        :foreground ,muted-fg
        :weight normal
        :box nil
        :underline nil)))
    (face-spec-set
     'chromel-tab-line-tab-hover
     `((((type graphic))
        :inherit chromel-tab-line-bar
        :background ,hover-bg
        :foreground ,fg
        :weight normal
        :box ,hover-box
        :underline nil)
       (t
        :inherit chromel-tab-line-bar
        :background ,hover-bg
        :foreground ,fg
        :box nil
        :underline nil)))
    (face-spec-set
     'chromel-tab-line-separator
     `((((type graphic))
        :inherit chromel-tab-line-bar
        :background ,bar-bg
        :foreground ,sep-fg
        :weight light
        :box ,bar-box
        :underline nil)
       (t
        :inherit chromel-tab-line-bar
        :background ,bar-bg
        :foreground ,sep-fg
        :box nil
        :underline nil)))
    (face-spec-set
     'chromel-tab-line-close
     `((t :foreground ,close-fg :weight normal)))
    (face-spec-set
     'chromel-tab-line-close-current-hover
     `((((type graphic))
        :inherit (error chromel-tab-line-tab-current)
        :background ,active-bg
        :box ,active-box
        :underline ,(if pill-p nil `(:color ,accent :style line :position t)))
       (t
        :inherit (error chromel-tab-line-tab-current))))
    (face-spec-set
     'chromel-tab-line-close-inactive-hover
     `((((type graphic))
        :inherit (error chromel-tab-line-tab-hover)
        :background ,hover-bg
        :box ,hover-box
        :underline nil)
       (t
        :inherit (error chromel-tab-line-tab-hover))))
    (face-spec-set
     'chromel-tab-line-new
     `((t :inherit chromel-tab-line-tab-inactive)))
    (face-spec-set
     'chromel-tab-line-new-hover
     `((t :inherit chromel-tab-line-tab-hover)))
    (face-spec-set
     'chromel-tab-line-scroll
     `((t :inherit chromel-tab-line-tab-inactive))))
  (chromel-tab-line-refresh))

(add-hook 'enable-theme-functions #'chromel-tab-line-refresh-faces)

;;; Browser Tab State Helpers

(defun chromel-tab-line--ordered-tabs ()
  "Return live browser buffers in tab order (oldest left, newest right)."
  (or (when (fboundp 'chromel--buffers)
        (chromel--buffers))
      (when (derived-mode-p 'chromel-mode)
        (list (current-buffer)))))

(defun chromel-tab-line--buffer-index (buffer)
  "Return numeric buffer suffix index for BUFFER, or nil."
  (when (buffer-live-p buffer)
    (let ((name (buffer-name buffer)))
      (when (string-match "<\\([0-9]+\\)>\\'" name)
        (string-to-number (match-string 1 name))))))

(defun chromel-tab-line--display-status (buffer)
  "Return normalized display status for browser BUFFER."
  (if (not (buffer-live-p buffer))
      "closed"
    (with-current-buffer buffer
      (let ((status (or chromel--status "")))
        (cond
         ((or chromel--activation-error
              (and (not (string-empty-p status))
                   (not (member status '("Loading" "Not loaded" "Closed")))))
          "error")
         ((equal status "Loading")
          "loading")
         ((or chromel--pending (equal status "Not loaded"))
          "pending")
         ((equal status "Closed")
          "closed")
         (t
          "ready"))))))

(defun chromel-tab-line--status-glyph-and-face (status)
  "Return (GLYPH . FACE) for normalized STATUS."
  (pcase status
    ("loading"
     (cons "●" 'chromel-tab-line-status-loading))
    ("error"
     (cons "●" 'chromel-tab-line-status-error))
    ("pending"
     (cons "○" 'chromel-tab-line-status-pending))
    (_
     (cons "○" 'chromel-tab-line-status-ready))))

(defun chromel-tab-line--status-svg-spec (status dark-p)
  "Return plist (:color HEX :filled BOOL :halo BOOL :dashed BOOL) for STATUS."
  (pcase status
    ("loading"
     (list :color (chromel-tab-line--face-fg-hex
                   'font-lock-constant-face (if dark-p "#60a5fa" "#2563eb"))
           :filled t :halo t :dashed nil))
    ("error"
     (list :color (chromel-tab-line--face-fg-hex
                   'error (if dark-p "#f87171" "#dc2626"))
           :filled t :halo t :dashed nil))
    ("pending"
     (list :color (chromel-tab-line--face-fg-hex
                   'shadow (if dark-p "#8b949e" "#8c9a9b"))
           :filled nil :halo nil :dashed t))
    (_
     (list :color (chromel-tab-line--face-fg-hex
                   'shadow (if dark-p "#8b949e" "#8c9a9b"))
           :filled nil :halo nil :dashed nil))))

(defun chromel-tab-line--url-label (url)
  "Return a concise fallback label derived from URL, or nil."
  (when (and (stringp url) (not (string-empty-p url)))
    (let ((parsed (ignore-errors (url-generic-parse-url url))))
      (cond
       ((and parsed (stringp (url-host parsed))
             (not (string-empty-p (url-host parsed))))
        (let ((host (url-host parsed)))
          (if (string-prefix-p "www." host)
              (substring host 4)
            host)))
       ((string-prefix-p "file://" url)
        (let ((name (file-name-nondirectory (directory-file-name url))))
          (if (string-empty-p name) url name)))
       (t url)))))

(defun chromel-tab-line--tab-label (buffer)
  "Return raw display title for browser BUFFER."
  (if (not (buffer-live-p buffer))
      "Browser"
    (with-current-buffer buffer
      (let ((title (string-trim (or chromel--title ""))))
        (cond
         ((and (not (string-empty-p title))
               (not (equal title "Browser")))
          title)
         ((chromel-tab-line--url-label chromel--url))
         ((not (string-empty-p title)) title)
         (t "New Tab"))))))

(defun chromel-tab-line--escape-percent (text)
  "Escape `%' characters in TEXT for mode-line/tab-line rendering."
  (string-replace "%" "%%" text))

(defun chromel-tab-line--xml-escape (text)
  "Escape XML special characters in TEXT for SVG embedding."
  (let ((s text))
    (setq s (string-replace "&" "&amp;" s))
    (setq s (string-replace "<" "&lt;" s))
    (setq s (string-replace ">" "&gt;" s))
    (setq s (string-replace "\"" "&quot;" s))
    (setq s (string-replace "'" "&#39;" s))
    s))

(defun chromel-tab-line--truncate (text max-width)
  "Truncate TEXT to MAX-WIDTH columns using an ellipsis."
  (if (<= (string-width text) max-width)
      text
    (let ((ellipsis (if (display-graphic-p) "…" "..")))
      (truncate-string-to-width text max-width nil nil ellipsis))))

(defun chromel-tab-line--tooltip (buffer status)
  "Build multi-line hover preview text for browser BUFFER with STATUS."
  (if (not (buffer-live-p buffer))
      "Closed tab"
    (with-current-buffer buffer
      (let* ((title (chromel-tab-line--tab-label buffer))
             (url (or chromel--url ""))
             (raw-status (string-trim (or chromel--status "")))
             (status-label (pcase status
                             ("loading" "loading")
                             ("pending" "not loaded")
                             ("error" (or chromel--activation-error
                                          (and (not (string-empty-p raw-status))
                                               raw-status)
                                          "error"))
                             (_ nil)))
             (lines (list (if status-label
                              (format "%s  [%s]" title status-label)
                            title))))
        (unless (string-empty-p url)
          (push url lines))
        (when (and chromel--find-active
                   (stringp chromel--find-status)
                   (not (string-empty-p (string-trim chromel--find-status))))
          (push (string-trim chromel--find-status) lines))
        (string-join (nreverse lines) "\n")))))

;;; Mouse Event & Keymaps

(defun chromel-tab-line--event-start (event)
  "Return the start position info for mouse EVENT, or nil."
  (when (consp event)
    (event-start event)))

(defun chromel-tab-line--event-window (event)
  "Return the window targeted by mouse EVENT, or the selected window."
  (or (when-let* ((posn (chromel-tab-line--event-start event)))
        (posn-window posn))
      (selected-window)))

(defun chromel-tab-line--event-buffer (event)
  "Return the browser buffer stored on the clicked tab-line string."
  (when-let* ((posn (chromel-tab-line--event-start event))
              (str-pos (posn-string posn))
              (str (car str-pos)))
    (or (when (and (integerp (cdr str-pos))
                   (>= (cdr str-pos) 0)
                   (< (cdr str-pos) (length str)))
          (get-text-property (cdr str-pos) 'chromel-tab-buffer str))
        (and (> (length str) 0)
             (get-text-property 0 'chromel-tab-buffer str)))))

(defvar chromel-tab-line-tab-map
  (let ((map (make-sparse-keymap)))
    (define-key map [tab-line down-mouse-1] #'chromel-tab-line-click-select)
    (define-key map [tab-line mouse-2] #'chromel-tab-line-click-close)
    map)
  "Keymap attached to each browser tab.")

(defvar chromel-tab-line-close-map
  (let ((map (make-sparse-keymap)))
    (define-key map [tab-line down-mouse-1] #'ignore)
    (define-key map [tab-line mouse-1] #'chromel-tab-line-click-close)
    (define-key map [tab-line mouse-2] #'chromel-tab-line-click-close)
    map)
  "Keymap attached to each tab's close button.")

(defvar chromel-tab-line-new-map
  (let ((map (make-sparse-keymap)))
    (define-key map [tab-line down-mouse-1] #'ignore)
    (define-key map [tab-line mouse-1] #'chromel-tab-line-click-new)
    map)
  "Keymap attached to the `+' new tab button.")

(defvar chromel-tab-line-scroll-left-map
  (let ((map (make-sparse-keymap)))
    (define-key map [tab-line down-mouse-1] #'chromel-tab-line-scroll-left)
    map)
  "Keymap attached to the left overflow scroll button.")

(defvar chromel-tab-line-scroll-right-map
  (let ((map (make-sparse-keymap)))
    (define-key map [tab-line down-mouse-1] #'chromel-tab-line-scroll-right)
    map)
  "Keymap attached to the right overflow scroll button.")

;;; Tab Switching & Lifecycle Actions

(defun chromel-tab-line--show-buffer-in-window (buffer &optional window)
  "Display browser BUFFER in WINDOW (defaults to selected window)."
  (unless (buffer-live-p buffer)
    (chromel-tab-line-refresh)
    (user-error "Browser tab is no longer live"))
  (let ((win (or window (selected-window))))
    (when (window-live-p win)
      (select-window win)
      (set-window-parameter win 'chromel-tab-line-manual-scroll nil))
    (if (and (fboundp 'chromel--select-buffer)
             (fboundp 'chromel--buffers)
             (memq buffer (chromel--buffers)))
        (chromel--select-buffer buffer)
      (when (window-live-p win)
        (set-window-buffer win buffer)))
    (chromel-tab-line-refresh)))

(defun chromel-tab-line-click-select (event)
  "Switch the clicked window to the browser tab under mouse EVENT."
  (interactive "e")
  (when-let* ((buffer (chromel-tab-line--event-buffer event)))
    (chromel-tab-line--show-buffer-in-window
     buffer (chromel-tab-line--event-window event))))

(defun chromel-tab-line--close-buffer (buffer &optional window)
  "Close browser BUFFER, switching WINDOW to an adjacent tab if needed."
  (unless (buffer-live-p buffer)
    (chromel-tab-line-refresh)
    (user-error "Browser tab is no longer live"))
  (let* ((win (or window (selected-window)))
         (tabs (chromel-tab-line--ordered-tabs))
         (idx (cl-position buffer tabs))
         (showing-p (and (window-live-p win)
                         (eq (window-buffer win) buffer)))
         (label (chromel-tab-line--tab-label buffer))
         (fallback (when (and showing-p idx (> (length tabs) 1))
                     (or (nth (1+ idx) tabs)
                         (and (> idx 0) (nth (1- idx) tabs))))))
    (when (fboundp 'chromel--release-focus)
      (chromel--release-focus))
    (when (or (not chromel-tab-line-confirm-close)
              (y-or-n-p (format "Close tab %s? " label)))
      (when (kill-buffer buffer)
        (when (and fallback (buffer-live-p fallback) (window-live-p win))
          (chromel-tab-line--show-buffer-in-window fallback win)))
      (chromel-tab-line-refresh))))

(defun chromel-tab-line-click-close (event)
  "Close the browser tab clicked by mouse EVENT."
  (interactive "e")
  (when-let* ((buffer (chromel-tab-line--event-buffer event)))
    (chromel-tab-line--close-buffer
     buffer (chromel-tab-line--event-window event))))

(defun chromel-tab-line-click-new (event)
  "Open a new Chromel browser tab in the clicked window."
  (interactive "e")
  (let ((win (chromel-tab-line--event-window event)))
    (when (fboundp 'chromel--release-focus)
      (chromel--release-focus))
    (when (window-live-p win)
      (select-window win))
    (call-interactively chromel-tab-line-new-tab-function)))

(defun chromel-tab-line-scroll-left (event)
  "Scroll the clicked window's tab line one tab to the left."
  (interactive "e")
  (let* ((win (chromel-tab-line--event-window event))
         (offset (or (window-parameter win 'chromel-tab-line-offset) 0)))
    (set-window-parameter win 'chromel-tab-line-offset (max 0 (1- offset)))
    (set-window-parameter win 'chromel-tab-line-manual-scroll t)
    (chromel-tab-line-refresh)))

(defun chromel-tab-line-scroll-right (event)
  "Scroll the clicked window's tab line one tab to the right."
  (interactive "e")
  (let* ((win (chromel-tab-line--event-window event))
         (tabs (chromel-tab-line--ordered-tabs))
         (offset (or (window-parameter win 'chromel-tab-line-offset) 0))
         (max-offset (max 0 (1- (length tabs)))))
    (set-window-parameter win 'chromel-tab-line-offset
                          (min max-offset (1+ offset)))
    (set-window-parameter win 'chromel-tab-line-manual-scroll t)
    (chromel-tab-line-refresh)))

;;; Interactive Keyboard Commands

(defun chromel-tab-line--step (delta)
  "Switch the current window's browser tab by DELTA steps."
  (let* ((tabs (chromel-tab-line--ordered-tabs))
         (count (length tabs))
         (current (current-buffer))
         (idx (cl-position current tabs)))
    (when (zerop count)
      (user-error "No live Chromel browser tabs"))
    (if (= count 1)
        (message "Only one Chromel tab open")
      (let* ((raw (+ (or idx 0) delta))
             (next-idx (if chromel-tab-line-cycle
                           (mod raw count)
                         (max 0 (min (1- count) raw)))))
        (set-window-parameter nil 'chromel-tab-line-manual-scroll nil)
        (chromel-tab-line--show-buffer-in-window (nth next-idx tabs))))))

;;;###autoload
(defun chromel-tab-line-next (&optional count)
  "Switch to the next Chromel browser tab (COUNT steps right)."
  (interactive "p")
  (chromel-tab-line--step (or count 1)))

;;;###autoload
(defun chromel-tab-line-previous (&optional count)
  "Switch to the previous Chromel browser tab (COUNT steps left)."
  (interactive "p")
  (chromel-tab-line--step (- (or count 1))))

;;;###autoload
(defun chromel-tab-line-select-index (index)
  "Switch to the 1-based INDEX Chromel browser tab."
  (interactive "p")
  (let* ((tabs (chromel-tab-line--ordered-tabs))
         (target (and (> index 0) (nth (1- index) tabs))))
    (unless target
      (user-error "No Chromel tab %d" index))
    (set-window-parameter nil 'chromel-tab-line-manual-scroll nil)
    (chromel-tab-line--show-buffer-in-window target)))

;;;###autoload
(defun chromel-tab-line-close-current ()
  "Close the current Chromel browser tab."
  (interactive)
  (unless (memq (current-buffer) (chromel-tab-line--ordered-tabs))
    (user-error "This is not a live Chromel buffer"))
  (chromel-tab-line--close-buffer (current-buffer) (selected-window)))

;;;###autoload
(defun chromel-tab-line-toggle ()
  "Toggle the Chromel tab line on or off."
  (interactive)
  (setq chromel-tab-line-enable (not chromel-tab-line-enable))
  (chromel-tab-line--apply-all-buffers)
  (message "Chromel tab line %s"
           (if chromel-tab-line-enable "enabled" "disabled")))

;;; Shared Layout Helpers

(defun chromel-tab-line--show-close-p (selected-p)
  "Return non-nil if close button should be shown for tab with SELECTED-P."
  (pcase chromel-tab-line-show-close-button
    ('selected selected-p)
    ('nil nil)
    (_ t)))

(defun chromel-tab-line--tab-display-text (buffer index max-title)
  "Return truncated display text (number + title + buffer index) for BUFFER."
  (let* ((label (chromel-tab-line--tab-label buffer))
         (short (chromel-tab-line--truncate label max-title))
         (buf-index (chromel-tab-line--buffer-index buffer))
         (suffix (if buf-index (format " <%d>" buf-index) ""))
         (num (if chromel-tab-line-show-numbers (format "%d " index) "")))
    (concat num short suffix)))

(defun chromel-tab-line--tab-column-width (buffer index selected-p max-title)
  "Return approximate column width for BUFFER's rendered tab."
  (let* ((text (chromel-tab-line--tab-display-text buffer index max-title))
         (close-w (if (chromel-tab-line--show-close-p selected-p) 3 1)))
    (+ 2 ;; leading padding
       2 ;; icon + space
       (string-width text)
       close-w)))

(defun chromel-tab-line--choose-title-width (tabs current-buffer avail-cols)
  "Choose a per-tab title width for TABS to fit AVAIL-COLS when possible."
  (let* ((max-w (max 4 chromel-tab-line-max-title-width))
         (min-w (min max-w (max 4 chromel-tab-line-min-title-width)))
         (width max-w)
         (total (lambda (w)
                  (let ((sum 0) (i 1))
                    (dolist (buf tabs sum)
                      (setq sum (+ sum
                                   (chromel-tab-line--tab-column-width
                                    buf i (eq buf current-buffer) w)
                                   1))
                      (setq i (1+ i)))))))
    (while (and (> width min-w)
                (> (funcall total width) avail-cols))
      (setq width (1- width)))
    width))

(defun chromel-tab-line--visible-range (tabs current-buffer avail-cols title-w)
  "Return (START . END) slice of TABS fitting AVAIL-COLS.
START is inclusive, END is exclusive."
  (let* ((count (length tabs))
         (widths (cl-loop for buf in tabs
                          for i from 1
                          collect (1+ (chromel-tab-line--tab-column-width
                                       buf i (eq buf current-buffer) title-w))))
         (total (apply #'+ widths)))
    (if (<= total avail-cols)
        (progn
          (set-window-parameter nil 'chromel-tab-line-offset 0)
          (set-window-parameter nil 'chromel-tab-line-manual-scroll nil)
          (cons 0 count))
      (let* ((budget (max 12 (- avail-cols 6))) ;; room for `‹' and `›'
             (cur-idx (or (cl-position current-buffer tabs) 0))
             (manual (window-parameter nil 'chromel-tab-line-manual-scroll))
             (start (max 0 (min (1- count)
                                (or (window-parameter nil 'chromel-tab-line-offset) 0))))
             (fit-end (lambda (s)
                        (let ((used 0) (e s))
                          (while (and (< e count)
                                      (or (= e s)
                                          (<= (+ used (nth e widths)) budget)))
                            (setq used (+ used (nth e widths))
                                  e (1+ e)))
                          e)))
             (end (funcall fit-end start)))
        (unless manual
          (when (< cur-idx start)
            (setq start cur-idx
                  end (funcall fit-end start)))
          (while (and (>= cur-idx end) (< start cur-idx))
            (setq start (1+ start)
                  end (funcall fit-end start))))
        (set-window-parameter nil 'chromel-tab-line-offset start)
        (cons start end)))))

;;; SVG Rounded Pill Renderer (Rex Style)

(defun chromel-tab-line--svg-font-family ()
  "Return a clean font-family stack for SVG tab text."
  (let ((family (face-attribute 'default :family nil t)))
    (if (and (stringp family) (not (string-empty-p family)))
        (format "%s, -apple-system, BlinkMacSystemFont, sans-serif"
                (chromel-tab-line--xml-escape family))
      "-apple-system, BlinkMacSystemFont, sans-serif")))

(defun chromel-tab-line--svg-font-size ()
  "Return UI tab font size in pixels scaled cleanly from the frame font."
  (let* ((pt (face-attribute 'default :height nil t))
         (px (if (integerp pt) (* (/ pt 10.0) 0.76) 13.0)))
    (max 11.5 (min 15.0 px))))

(defun chromel-tab-line--measure-svg-text (text)
  "Estimate pixel width of TEXT rendered at the tab SVG font size."
  (let ((ratio (/ (chromel-tab-line--svg-font-size)
                  (max 12.0 (if (integerp (face-attribute 'default :height nil t))
                                (/ (face-attribute 'default :height nil t) 10.0)
                              16.0)))))
    (if (and (display-graphic-p) (fboundp 'string-pixel-width))
        (max 16 (ceiling (string-pixel-width
                          (propertize text 'face (list :height ratio)))))
      (max 16 (* (string-width text) 8)))))

(defun chromel-tab-line--svg-status-dot (status dark-p cx cy)
  "Return SVG markup for the status indicator dot at (CX, CY)."
  (let* ((spec (chromel-tab-line--status-svg-spec status dark-p))
         (color (plist-get spec :color))
         (filled (plist-get spec :filled))
         (halo (plist-get spec :halo))
         (dashed (plist-get spec :dashed)))
    (concat
     (when halo
       (format "<circle cx=\"%.1f\" cy=\"%.1f\" r=\"5.8\" fill=\"%s\" fill-opacity=\"%s\"/>"
               cx cy color (if dark-p "0.24" "0.18")))
     (cond
      (filled
       (format "<circle cx=\"%.1f\" cy=\"%.1f\" r=\"3.3\" fill=\"%s\"/>"
               cx cy color))
      (dashed
       (format "<circle cx=\"%.1f\" cy=\"%.1f\" r=\"3.0\" fill=\"none\" stroke=\"%s\" stroke-width=\"1.25\" stroke-dasharray=\"2.1 1.6\" stroke-opacity=\"0.75\"/>"
               cx cy color))
      (t
       (format "<circle cx=\"%.1f\" cy=\"%.1f\" r=\"3.0\" fill=\"none\" stroke=\"%s\" stroke-width=\"1.35\"/>"
               cx cy color))))))

(defun chromel-tab-line--svg-pill-body (text status selected-p show-close palette)
  "Build SVG markup for a pill tab body (left-rounded or full pill).
TEXT is the unescaped tab label.  When SHOW-CLOSE is non-nil, the right
edge stays flat to join seamlessly with the close-button cap."
  (let* ((dark-p (plist-get palette :dark-p))
         (pill-h (max 22 chromel-tab-line-pill-height))
         (svg-h (+ pill-h 4))
         (top 1.5)
         (bot (+ top pill-h))
         (cy (+ top (/ pill-h 2.0)))
         (r (min (max 4 chromel-tab-line-pill-radius) (/ pill-h 2.0)))
         (text-w (ceiling (* 1.05 (chromel-tab-line--measure-svg-text text))))
         (dot-x 13.5)
         (text-x 23.5)
         (right-pad (if show-close 8 14))
         (w (max (+ (round text-x) text-w right-pad)
                 (if show-close 56 72)))
         (fill (if selected-p
                   (plist-get palette :active-bg)
                 (plist-get palette :inactive-pill-bg)))
         (border (if selected-p
                     (plist-get palette :active-border)
                   (plist-get palette :inactive-border)))
         (fg (if selected-p
                 (plist-get palette :fg)
               (plist-get palette :muted-fg)))
         (weight (if selected-p "600" "400"))
         (font-size (chromel-tab-line--svg-font-size))
         (font-family (chromel-tab-line--svg-font-family))
         (escaped (chromel-tab-line--xml-escape text))
         (shadow-op (if dark-p "0.28" "0.08"))
         (bg-shape
          (if show-close
              (concat
               (when selected-p
                 (format "<path d=\"M %.1f,%.1f H %d V %.1f H %.1f A %.1f,%.1f 0 0 1 0.5,%.1f V %.1f A %.1f,%.1f 0 0 1 %.1f,%.1f Z\" fill=\"#000000\" fill-opacity=\"%s\"/>"
                         (+ 0.5 r) (+ top 1.0) w (+ bot 1.0)
                         (+ 0.5 r) r r (- (+ bot 1.0) r)
                         (+ top 1.0 r) r r (+ 0.5 r) (+ top 1.0)
                         shadow-op))
               (format "<path d=\"M %.1f,%.1f H %d V %.1f H %.1f A %.1f,%.1f 0 0 1 0.5,%.1f V %.1f A %.1f,%.1f 0 0 1 %.1f,%.1f Z\" fill=\"%s\"/>"
                       (+ 0.5 r) top w bot
                       (+ 0.5 r) r r (- bot r)
                       (+ top r) r r (+ 0.5 r) top
                       fill)
               (format "<path d=\"M %d,%.1f H %.1f A %.1f,%.1f 0 0 0 0.5,%.1f V %.1f A %.1f,%.1f 0 0 0 %.1f,%.1f H %d\" fill=\"none\" stroke=\"%s\" stroke-width=\"1\"/>"
                       w top (+ 0.5 r) r r (+ top r)
                       (- bot r) r r (+ 0.5 r) bot w
                       border))
            (concat
             (when selected-p
               (format "<rect x=\"0.5\" y=\"%.1f\" width=\"%d\" height=\"%d\" rx=\"%.1f\" fill=\"#000000\" fill-opacity=\"%s\"/>"
                       (+ top 1.0) (1- w) pill-h r shadow-op))
             (format "<rect x=\"0.5\" y=\"%.1f\" width=\"%d\" height=\"%d\" rx=\"%.1f\" fill=\"%s\" stroke=\"%s\" stroke-width=\"1\"/>"
                     top (1- w) pill-h r fill border)))))
    (format
     (concat "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"%d\" height=\"%d\" viewBox=\"0 0 %d %d\">"
             "%s"
             "%s"
             "<text x=\"%.1f\" y=\"%.1f\" dy=\"0.35em\" font-family=\"%s\" font-size=\"%.1f\" font-weight=\"%s\" fill=\"%s\">%s</text>"
             "</svg>")
     w svg-h w svg-h
     bg-shape
     (chromel-tab-line--svg-status-dot status dark-p dot-x cy)
     text-x cy font-family font-size weight fg escaped)))

(defun chromel-tab-line--svg-pill-close (selected-p palette)
  "Build SVG markup for the right rounded close-button cap of a pill tab."
  (let* ((dark-p (plist-get palette :dark-p))
         (pill-h (max 22 chromel-tab-line-pill-height))
         (svg-h (+ pill-h 4))
         (top 1.5)
         (bot (+ top pill-h))
         (cy (+ top (/ pill-h 2.0)))
         (r (min (max 4 chromel-tab-line-pill-radius) (/ pill-h 2.0)))
         (w 22)
         (cx 10.0)
         (fill (if selected-p
                   (plist-get palette :active-bg)
                 (plist-get palette :inactive-pill-bg)))
         (border (if selected-p
                     (plist-get palette :active-border)
                   (plist-get palette :inactive-border)))
         (close-fg (if selected-p
                       (plist-get palette :close-active-fg)
                     (plist-get palette :close-inactive-fg)))
         (shadow-op (if dark-p "0.28" "0.08"))
         (rx-edge (- w 0.5)))
    (format
     (concat "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"%d\" height=\"%d\" viewBox=\"0 0 %d %d\">"
             "%s"
             "<path d=\"M 0,%.1f H %.1f A %.1f,%.1f 0 0 1 %.1f,%.1f V %.1f A %.1f,%.1f 0 0 1 %.1f,%.1f H 0 Z\" fill=\"%s\"/>"
             "<path d=\"M 0,%.1f H %.1f A %.1f,%.1f 0 0 1 %.1f,%.1f V %.1f A %.1f,%.1f 0 0 1 %.1f,%.1f H 0\" fill=\"none\" stroke=\"%s\" stroke-width=\"1\"/>"
             "<path d=\"M %.1f,%.1f L %.1f,%.1f M %.1f,%.1f L %.1f,%.1f\" stroke=\"%s\" stroke-width=\"1.35\" stroke-linecap=\"round\"/>"
             "</svg>")
     w svg-h w svg-h
     (if selected-p
         (format "<path d=\"M 0,%.1f H %.1f A %.1f,%.1f 0 0 1 %.1f,%.1f V %.1f A %.1f,%.1f 0 0 1 %.1f,%.1f H 0 Z\" fill=\"#000000\" fill-opacity=\"%s\"/>"
                 (+ top 1.0) (- rx-edge r) r r rx-edge (+ top 1.0 r)
                 (- (+ bot 1.0) r) r r (- rx-edge r) (+ bot 1.0) shadow-op)
       "")
     top (- rx-edge r) r r rx-edge (+ top r) (- bot r) r r (- rx-edge r) bot fill
     top (- rx-edge r) r r rx-edge (+ top r) (- bot r) r r (- rx-edge r) bot border
     (- cx 2.8) (- cy 2.8) (+ cx 2.8) (+ cy 2.8)
     (+ cx 2.8) (- cy 2.8) (- cx 2.8) (+ cy 2.8)
     close-fg)))

(defun chromel-tab-line--svg-icon-button (kind palette)
  "Build SVG markup for a compact rounded icon button of KIND.
KIND is one of `new', `left', or `right'."
  (let* ((pill-h (max 22 chromel-tab-line-pill-height))
         (svg-h (+ pill-h 4))
         (top 1.5)
         (cy (+ top (/ pill-h 2.0)))
         (r (min (max 4 chromel-tab-line-pill-radius) (/ pill-h 2.0)))
         (w (if (eq kind 'new) pill-h 22))
         (cx (/ w 2.0))
         (fg (plist-get palette :muted-fg))
         (icon
          (pcase kind
            ('new
             (format "<path d=\"M %.1f,%.1f V %.1f M %.1f,%.1f H %.1f\" stroke=\"%s\" stroke-width=\"1.6\" stroke-linecap=\"round\"/>"
                     cx (- cy 4.5) (+ cy 4.5)
                     (- cx 4.5) cy (+ cx 4.5) fg))
            ('left
             (format "<path d=\"M %.1f,%.1f L %.1f,%.1f L %.1f,%.1f\" fill=\"none\" stroke=\"%s\" stroke-width=\"1.6\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/>"
                     (+ cx 2.0) (- cy 4.2) (- cx 2.2) cy (+ cx 2.0) (+ cy 4.2) fg))
            ('right
             (format "<path d=\"M %.1f,%.1f L %.1f,%.1f L %.1f,%.1f\" fill=\"none\" stroke=\"%s\" stroke-width=\"1.6\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/>"
                     (- cx 2.0) (- cy 4.2) (+ cx 2.2) cy (- cx 2.0) (+ cy 4.2) fg)))))
    (format
     (concat "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"%d\" height=\"%d\" viewBox=\"0 0 %d %d\">"
             "<rect x=\"0.5\" y=\"%.1f\" width=\"%d\" height=\"%d\" rx=\"%.1f\" fill=\"%s\" stroke=\"%s\" stroke-width=\"1\"/>"
             "%s"
             "</svg>")
     w svg-h w svg-h
     top (1- w) pill-h r
     (plist-get palette :inactive-pill-bg)
     (plist-get palette :inactive-border)
     icon)))

(defun chromel-tab-line--svg-image (svg)
  "Create an inline Emacs SVG image spec from SVG markup."
  (create-image svg 'svg t :ascent 'center :margin '(0 . 3)))

(defun chromel-tab-line--pill-gap (pixels)
  "Return a bar-colored horizontal spacer of PIXELS width."
  (propertize " "
              'face 'chromel-tab-line-bar
              'display `(space :width (,pixels))))

(defun chromel-tab-line--format-pill-tab (buffer index selected-p title-w palette)
  "Return list of propertized SVG pill segments for browser BUFFER."
  (let* ((status (chromel-tab-line--display-status buffer))
         (text (chromel-tab-line--tab-display-text buffer index title-w))
         (label (chromel-tab-line--tab-label buffer))
         (tooltip (chromel-tab-line--tooltip buffer status))
         (show-close (chromel-tab-line--show-close-p selected-p))
         (body-svg (chromel-tab-line--svg-pill-body
                    text status selected-p show-close palette))
         (body (propertize
                " "
                'display (chromel-tab-line--svg-image body-svg)
                'face 'chromel-tab-line-bar
                'pointer 'hand
                'keymap chromel-tab-line-tab-map
                'help-echo tooltip
                'chromel-tab-buffer buffer
                'chromel-tab-selected selected-p
                'chromel-tab-text text)))
    (if show-close
        (let* ((close-svg (chromel-tab-line--svg-pill-close
                           selected-p palette))
               (close (propertize
                       " "
                       'display (chromel-tab-line--svg-image close-svg)
                       'face 'chromel-tab-line-bar
                       'pointer 'hand
                       'keymap chromel-tab-line-close-map
                       'help-echo (format "Close tab %s" label)
                       'chromel-tab-buffer buffer)))
          (list body close))
      (list body))))

;;; Flat Text Renderer (Fallback / Flat Style)

(defun chromel-tab-line--format-flat-tab (buffer index selected-p title-w)
  "Return list of propertized flat text segments for browser BUFFER."
  (let* ((status (chromel-tab-line--display-status buffer))
         (glyph-face (chromel-tab-line--status-glyph-and-face status))
         (glyph (car glyph-face))
         (status-face (cdr glyph-face))
         (tab-face (if selected-p
                       'chromel-tab-line-tab-current
                     'chromel-tab-line-tab-inactive))
         (hover-face (if selected-p
                         'chromel-tab-line-tab-current
                       'chromel-tab-line-tab-hover))
         (label (chromel-tab-line--tab-label buffer))
         (short (chromel-tab-line--escape-percent
                 (chromel-tab-line--truncate label title-w)))
         (buf-index (chromel-tab-line--buffer-index buffer))
         (suffix (if buf-index (format " <%d>" buf-index) ""))
         (num (if chromel-tab-line-show-numbers (format "%d " index) ""))
         (tooltip (chromel-tab-line--tooltip buffer status))
         (show-close (chromel-tab-line--show-close-p selected-p))
         (body (concat "  " num glyph " " short suffix (if show-close " " "  "))))
    (add-text-properties
     0 (length body)
     (list 'face tab-face
           'mouse-face hover-face
           'keymap chromel-tab-line-tab-map
           'help-echo tooltip
           'chromel-tab-buffer buffer
           'chromel-tab-selected selected-p)
     body)
    (let ((glyph-start (+ 2 (length num))))
      (add-face-text-property glyph-start (+ glyph-start (length glyph))
                              status-face nil body))
    (if show-close
        (let* ((close-hover (if selected-p
                                'chromel-tab-line-close-current-hover
                              'chromel-tab-line-close-inactive-hover))
               (close (propertize
                       "× "
                       'face (list 'chromel-tab-line-close tab-face)
                       'mouse-face close-hover
                       'keymap chromel-tab-line-close-map
                       'help-echo (format "Close tab %s" label)
                       'chromel-tab-buffer buffer)))
          (list body close))
      (list body))))

(defun chromel-tab-line--separator ()
  "Return a subtle flat vertical separator between inactive flat tabs."
  (propertize "│" 'face 'chromel-tab-line-separator))

(defun chromel-tab-line--new-button (&optional pill-p palette)
  "Return the `+' new-tab button (SVG pill when PILL-P, else text)."
  (if pill-p
      (propertize " "
                  'display (chromel-tab-line--svg-image
                            (chromel-tab-line--svg-icon-button 'new palette))
                  'face 'chromel-tab-line-bar
                  'pointer 'hand
                  'keymap chromel-tab-line-new-map
                  'help-echo "New browser tab")
    (propertize " + "
                'face 'chromel-tab-line-new
                'mouse-face 'chromel-tab-line-new-hover
                'keymap chromel-tab-line-new-map
                'help-echo "New browser tab")))

(defun chromel-tab-line--scroll-button (direction &optional pill-p palette)
  "Return a scroll button for DIRECTION (`left' or `right')."
  (let ((map (if (eq direction 'left)
                 chromel-tab-line-scroll-left-map
               chromel-tab-line-scroll-right-map))
        (tip (if (eq direction 'left) "Scroll tabs left" "Scroll tabs right")))
    (if pill-p
        (propertize " "
                    'display (chromel-tab-line--svg-image
                              (chromel-tab-line--svg-icon-button
                               direction palette))
                    'face 'chromel-tab-line-bar
                    'pointer 'hand
                    'keymap map
                    'help-echo tip)
      (propertize (if (eq direction 'left) " ‹ " " › ")
                  'face 'chromel-tab-line-scroll
                  'mouse-face 'chromel-tab-line-tab-hover
                  'keymap map
                  'help-echo tip))))

(defun chromel-tab-line--render ()
  "Build the tab-line format list for the current window."
  (let* ((tabs (chromel-tab-line--ordered-tabs))
         (current (current-buffer))
         (pill-p (chromel-tab-line--use-svg-pills-p))
         (palette (when pill-p (chromel-tab-line--palette)))
         (win-cols (max 20 (or (window-body-width) 80)))
         (avail-cols (max 16 (- win-cols
                                (if chromel-tab-line-show-new-button 5 2))))
         (title-w (chromel-tab-line--choose-title-width
                   tabs current avail-cols))
         (range (chromel-tab-line--visible-range
                 tabs current avail-cols title-w))
         (start (car range))
         (end (cdr range))
         (count (length tabs))
         (parts nil))
    (when pill-p
      (push (chromel-tab-line--pill-gap 8) parts))
    (when (> start 0)
      (push (chromel-tab-line--scroll-button 'left pill-p palette) parts)
      (when pill-p
        (push (chromel-tab-line--pill-gap 6) parts)))
    (cl-loop for i from start below end
             for buf = (nth i tabs)
             for selected-p = (eq buf current)
             for prev-selected-p = (and (> i start)
                                        (eq (nth (1- i) tabs) current))
             do
             (when (> i start)
               (if pill-p
                   (push (chromel-tab-line--pill-gap 6) parts)
                 (when (and (not selected-p) (not prev-selected-p))
                   (push (chromel-tab-line--separator) parts))))
             (dolist (piece (if pill-p
                                (chromel-tab-line--format-pill-tab
                                 buf (1+ i) selected-p title-w palette)
                              (chromel-tab-line--format-flat-tab
                               buf (1+ i) selected-p title-w)))
               (push piece parts)))
    (when (< end count)
      (when pill-p
        (push (chromel-tab-line--pill-gap 6) parts))
      (push (chromel-tab-line--scroll-button 'right pill-p palette) parts))
    (when chromel-tab-line-show-new-button
      (when pill-p
        (push (chromel-tab-line--pill-gap 6) parts))
      (push (chromel-tab-line--new-button pill-p palette) parts))
    (nreverse parts)))

(defun chromel-tab-line--format ()
  "Return cached or freshly rendered tab-line format for the current window."
  (when chromel-tab-line-enable
    (let* ((win (selected-window))
           (make-key
            (lambda ()
              (list chromel-tab-line--generation
                    (current-buffer)
                    (window-body-width win)
                    (window-parameter win 'chromel-tab-line-offset)
                    chromel-tab-line-style
                    (display-graphic-p))))
           (key (funcall make-key))
           (cache (window-parameter win 'chromel-tab-line-cache)))
      (if (and cache (equal (car cache) key))
          (cdr cache)
        (let ((rendered (chromel-tab-line--render)))
          (set-window-parameter win 'chromel-tab-line-cache
                                (cons (funcall make-key) rendered))
          rendered)))))

;;; Buffer Setup & Lifecycle Hooks

(defun chromel-tab-line--clear-face-remaps ()
  "Remove buffer-local tab-line face remappings."
  (dolist (cookie chromel-tab-line--face-cookies)
    (ignore-errors
      (face-remap-remove-relative cookie)))
  (setq-local chromel-tab-line--face-cookies nil))

(defun chromel-tab-line--install-face-remaps ()
  "Remap built-in `tab-line' faces buffer-locally to our bar face."
  (chromel-tab-line--clear-face-remaps)
  (let ((cookies nil))
    (dolist (face '(tab-line tab-line-active tab-line-inactive))
      (when (facep face)
        (push (face-remap-add-relative face 'chromel-tab-line-bar) cookies)))
    (setq-local chromel-tab-line--face-cookies cookies)))

(defun chromel-tab-line-setup-buffer ()
  "Configure or remove the Chromel tab line in the current buffer."
  (if chromel-tab-line-enable
      (progn
        (chromel-tab-line--install-face-remaps)
        (setq-local tab-line-format '(:eval (chromel-tab-line--format))))
    (chromel-tab-line--clear-face-remaps)
    (setq-local tab-line-format nil)))

(defun chromel-tab-line-teardown-buffer ()
  "Remove Chromel tab-line setup when leaving `chromel-mode'."
  (chromel-tab-line--clear-face-remaps)
  (setq-local tab-line-format nil))

(defun chromel-tab-line-refresh ()
  "Invalidate cached tab lines and trigger redisplay."
  (cl-incf chromel-tab-line--generation)
  (force-mode-line-update t))

(defun chromel-tab-line--apply-all-buffers ()
  "Apply current `chromel-tab-line-enable' state to all live browser buffers."
  (dolist (buffer (buffer-list))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when (derived-mode-p 'chromel-mode)
          (chromel-tab-line-setup-buffer)))))
  (chromel-tab-line-refresh))

;; Initialize theme-aware faces and apply to any already-open browser buffers
;; (important for hot-reloading).
(chromel-tab-line-refresh-faces)
(chromel-tab-line--apply-all-buffers)

(provide 'chromel-tab-line)

;;; chromel-tab-line.el ends here
