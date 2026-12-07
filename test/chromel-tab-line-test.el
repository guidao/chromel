;;; chromel-tab-line-test.el --- Tests for Chromel tab line -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'chromel)

(defun chromel-tab-line-test--make-tab (url title &optional status pending)
  "Create a test Chromel buffer with URL, TITLE, STATUS, and PENDING."
  (let ((buf (chromel--make-tab url title)))
    (with-current-buffer buf
      (setq chromel--pending pending
            chromel--status (or status (if pending "Not loaded" ""))))
    buf))

(defun chromel-tab-line-test--teardown (buffers)
  "Kill BUFFERS and restore default tab-line/header-line settings."
  (let ((chromel--session-inhibit t))
    (dolist (buf buffers)
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (setq-local kill-buffer-hook nil
                      chromel--id nil))
        (kill-buffer buf))))
  (setq chromel--tabs nil
        chromel--pages (make-hash-table :test #'eql)
        chromel-tab-line-enable t
        chromel-show-header-line nil)
  (chromel-tab-line--apply-all-buffers)
  (chromel--apply-all-headers))

(ert-deftest chromel-tab-line-enables-by-default-and-hides-header-line ()
  "Browser buffers enable tab-line, hide URL header-line, and toggle cleanly."
  (let ((chromel--tabs nil)
        (chromel--pages (make-hash-table :test #'eql))
        (chromel--session-inhibit t)
        buf)
    (unwind-protect
        (progn
          (setq buf (chromel-tab-line-test--make-tab "https://example.org" "Example"))
          (with-current-buffer buf
            (should (null header-line-format))
            (should (equal tab-line-format '(:eval (chromel-tab-line--format))))
            (should chromel-tab-line--face-cookies))
          (chromel-tab-line-toggle)
          (should-not chromel-tab-line-enable)
          (with-current-buffer buf
            (should (null tab-line-format))
            (should (null chromel-tab-line--face-cookies)))
          (chromel-tab-line-toggle)
          (should chromel-tab-line-enable)
          (with-current-buffer buf
            (should (equal tab-line-format '(:eval (chromel-tab-line--format)))))
          ;; Enabling `chromel-show-header-line' restores the URL header line.
          (custom-set-variables '(chromel-show-header-line t))
          (with-current-buffer buf
            (should (equal header-line-format chromel--header-line-format)))
          (custom-set-variables '(chromel-show-header-line nil))
          (with-current-buffer buf
            (should (null header-line-format)))
          ;; Major mode change tears down tab-line cleanly.
          (with-current-buffer buf
            (fundamental-mode)
            (should (null tab-line-format))
            (should (null chromel-tab-line--face-cookies))))
      (chromel-tab-line-test--teardown (list buf)))))

(ert-deftest chromel-tab-line-renders-tab-order-and-separators ()
  "Tabs render in tab order, omit dividers next to active tab, and end with +."
  (let ((chromel--tabs nil)
        (chromel--pages (make-hash-table :test #'eql))
        (chromel--session-inhibit t)
        a b c)
    (unwind-protect
        (progn
          (setq a (chromel-tab-line-test--make-tab "https://alpha.example" "Alpha")
                b (chromel-tab-line-test--make-tab "https://beta.example" "Beta" "Loading")
                c (chromel-tab-line-test--make-tab "https://gamma.example" "Gamma" "ERR_FAILED"))
          (with-current-buffer a
            (let* ((parts (chromel-tab-line--render))
                   (plain (mapconcat #'substring-no-properties parts "")))
              (should (string-match-p "○ Alpha.*● Beta.*│.*● Gamma.*\\+" plain))
              ;; No divider right after active tab `Alpha'.
              (should-not (string-match-p "Alpha.*│.*Beta" plain))
              ;; First piece is active tab with `chromel-tab-line-tab-current'.
              (should (eq (get-text-property 0 'face (car parts))
                          'chromel-tab-line-tab-current)))))
      (chromel-tab-line-test--teardown (list a b c)))))

(ert-deftest chromel-tab-line-title-fallback-and-percent-escaping ()
  "Placeholder titles fall back to URL host and percent signs are escaped."
  (let ((chromel--tabs nil)
        (chromel--pages (make-hash-table :test #'eql))
        (chromel--session-inhibit t)
        a b)
    (unwind-protect
        (progn
          (setq a (chromel-tab-line-test--make-tab "https://www.github.com/emacs" "Browser")
                b (chromel-tab-line-test--make-tab "https://example.org" "100% Native"))
          (with-current-buffer a
            (let* ((parts (chromel-tab-line--render))
                   (plain (mapconcat #'substring-no-properties parts "")))
              (should (string-match-p "github\\.com" plain))
              (should (string-match-p "100%% Native" plain)))))
      (chromel-tab-line-test--teardown (list a b)))))

(ert-deftest chromel-tab-line-status-and-tooltip-include-url-and-state ()
  "Tab glyph faces and hover tooltips reflect loading, error, pending, and URL."
  (let ((chromel--tabs nil)
        (chromel--pages (make-hash-table :test #'eql))
        (chromel--session-inhibit t)
        a b c)
    (unwind-protect
        (progn
          (setq a (chromel-tab-line-test--make-tab "https://docs.example/guide" "Guide" "Loading")
                b (chromel-tab-line-test--make-tab "https://fail.example" "Broken" "ERR_NAME_NOT_RESOLVED")
                c (chromel-tab-line-test--make-tab "https://lazy.example" "Deferred" "Not loaded" t))
          (with-current-buffer a
            (let* ((parts (chromel-tab-line--render))
                   (tab-a (nth 0 parts))
                   (tip-a (get-text-property 0 'help-echo tab-a))
                   (glyph-pos (string-match "●" tab-a)))
              (should glyph-pos)
              (should (memq 'chromel-tab-line-status-loading
                            (get-text-property glyph-pos 'face tab-a)))
              (should (string-match-p "Guide  \\[loading\\]" tip-a))
              (should (string-match-p "https://docs\\.example/guide" tip-a))))
          (should (equal (chromel-tab-line--display-status b) "error"))
          (should (string-match-p "ERR_NAME_NOT_RESOLVED"
                                  (chromel-tab-line--tooltip b "error")))
          (should (equal (chromel-tab-line--display-status c) "pending"))
          (should (string-match-p "\\[not loaded\\]"
                                  (chromel-tab-line--tooltip c "pending"))))
      (chromel-tab-line-test--teardown (list a b c)))))

(ert-deftest chromel-tab-line-overflow-scrolls-and-keeps-current-visible ()
  "Overflowing tabs show scroll indicators while keeping the active tab visible."
  (let ((chromel--tabs nil)
        (chromel--pages (make-hash-table :test #'eql))
        (chromel--session-inhibit t)
        tabs)
    (unwind-protect
        (progn
          (setq tabs
                (cl-loop for i from 1 to 8
                         collect (chromel-tab-line-test--make-tab
                                  (format "https://site-%d.example" i)
                                  (format "Site-%d" i))))
          (let ((last-tab (car (last tabs))))
            (with-current-buffer last-tab
              (set-window-parameter nil 'chromel-tab-line-offset 0)
              (set-window-parameter nil 'chromel-tab-line-manual-scroll nil)
              (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 40)))
                (let* ((parts (chromel-tab-line--render))
                       (plain (mapconcat #'substring-no-properties parts "")))
                  (should (string-match-p "‹" plain))
                  (should (string-match-p "Site-8" plain)))))))
      (chromel-tab-line-test--teardown tabs))))

(ert-deftest chromel-tab-line-keyboard-navigation-and-close ()
  "Next, previous, index selection, and closing tabs behave predictably."
  (let ((chromel--tabs nil)
        (chromel--pages (make-hash-table :test #'eql))
        (chromel--session-inhibit t)
        (chromel-tab-line-confirm-close nil)
        a b c)
    (unwind-protect
        (save-window-excursion
          (setq a (chromel-tab-line-test--make-tab "https://a.example" "A")
                b (chromel-tab-line-test--make-tab "https://b.example" "B")
                c (chromel-tab-line-test--make-tab "https://c.example" "C"))
          (let ((win (selected-window)))
            (cl-letf (((symbol-function 'chromel--command) #'ignore)
                      ((symbol-function 'chromel--ensure-browser) #'ignore)
                      ((symbol-function 'chromel--sync) #'ignore))
              (set-window-buffer win a)
              (chromel-tab-line-next)
              (should (eq (window-buffer win) b))
              (chromel-tab-line-previous)
              (should (eq (window-buffer win) a))
              ;; Wrap backward from first tab to last tab.
              (chromel-tab-line-previous)
              (should (eq (window-buffer win) c))
              ;; Select 1-based index.
              (chromel-tab-line-select-index 2)
              (should (eq (window-buffer win) b))
              ;; Closing active tab `b' switches to right neighbor `c'.
              (with-current-buffer b
                (chromel-tab-line-close-current))
              (should-not (buffer-live-p b))
              (should (eq (window-buffer win) c))
              ;; Closing background tab `a' keeps `c' displayed.
              (chromel-tab-line--close-buffer a win)
              (should-not (buffer-live-p a))
              (should (eq (window-buffer win) c)))))
      (chromel-tab-line-test--teardown (list a b c)))))

(ert-deftest chromel-tab-line-caches-until-browser-event-changes-state ()
  "Tab-line formatting reuses its window cache until browser state changes."
  (let ((chromel--tabs nil)
        (chromel--pages (make-hash-table :test #'eql))
        (chromel--session-inhibit t)
        (renders 0)
        (orig (symbol-function 'chromel-tab-line--render))
        buf)
    (unwind-protect
        (progn
          (setq buf (chromel-tab-line-test--make-tab "https://a.example" "Initial"))
          (with-current-buffer buf
            (setq chromel--id 42)
            (puthash 42 buf chromel--pages)
            (set-window-parameter nil 'chromel-tab-line-cache nil)
            (cl-letf (((symbol-function 'chromel-tab-line--render)
                       (lambda ()
                         (cl-incf renders)
                         (funcall orig))))
              (chromel-tab-line--format)
              (chromel-tab-line--format)
              (chromel-tab-line--format)
              (should (= renders 1))
              (chromel--handle-event '(:id 42 :type "title" :value "Updated Title"))
              (chromel-tab-line--format)
              (should (= renders 2)))))
      (chromel-tab-line-test--teardown (list buf)))))

(ert-deftest chromel-tab-line-svg-pill-renders-and-escapes-xml ()
  "SVG pill generator emits valid rounded pill markup and XML-escapes labels."
  (let* ((palette (chromel-tab-line--palette))
         (loading-svg (chromel-tab-line--svg-pill-body
                       "Docs <2> & Guide" "loading" t t palette))
         (pending-svg (chromel-tab-line--svg-pill-body
                       "Deferred" "pending" nil nil palette))
         (ready-svg (chromel-tab-line--svg-pill-body
                     "Ready" "ready" nil nil palette))
         (close-svg (chromel-tab-line--svg-pill-close t palette))
         (new-svg (chromel-tab-line--svg-icon-button 'new palette)))
    (should (string-prefix-p "<svg " loading-svg))
    (should (string-match-p "Docs &lt;2&gt; &amp; Guide" loading-svg))
    ;; Active loading pill includes glow halo and drop shadow.
    (should (string-match-p "r=\"5.8\"" loading-svg))
    (should (string-match-p "fill=\"#000000\"" loading-svg))
    ;; Pending deferred pill uses dashed hollow ring and full rect when close button hidden.
    (should (string-match-p "stroke-dasharray=" pending-svg))
    (should (string-match-p "<rect " pending-svg))
    ;; Ready pill uses solid hollow ring without halo.
    (should (string-match-p "fill=\"none\"" ready-svg))
    (should-not (string-match-p "r=\"5.8\"" ready-svg))
    ;; Close cap and new button emit vector path icons.
    (should (string-match-p "stroke-linecap=\"round\"" close-svg))
    (should (string-match-p "stroke-linecap=\"round\"" new-svg))))

(provide 'chromel-tab-line-test)

;;; chromel-tab-line-test.el ends here
