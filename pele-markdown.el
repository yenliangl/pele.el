;;; pele-markdown.el --- Live Mermaid previews in Markdown -*- lexical-binding: t; -*-

;; Copyright (C) 2026 pele.el contributors
;; Version: 0.0.1
;; Package-Requires: ((emacs "29.1"))
;; URL: https://github.com/LuciusChen/pele.el
;; Keywords: multimedia, text
;; SPDX-License-Identifier: MIT

;;; Commentary:
;; `pele-markdown-mode' adds live previews below Mermaid fenced code blocks.
;; Fences use markdown-mode's syntax context, or the existing Markdown tree
;; in markdown-ts-mode. Older markdown-mode versions need no parser patches.
;; Rendering, caching and preview lifecycle are shared with `pele-org-mode'.

;;; Code:

(require 'pele)

(defcustom pele-markdown-hide-source nil
  "Fold Mermaid source outside the active block when non-nil.
An anchor replaces the opening fence as a keyboard entry point.  Only closed
blocks with a successful preview are folded.  Point in another window or
an active region covering the block keeps its source visible."
  :type 'boolean :group 'pele)

(defvar-local pele-markdown--hide-source-active nil
  "Whether source hiding was enabled at the last visibility update.")

(defconst pele-markdown--source-label
  (propertize "▸ Mermaid" 'face 'shadow 'cursor t))

(declare-function treesit-buffer-root-node "treesit" (&optional language))
(declare-function treesit-query-capture "treesit" (node query &optional beg end node-only))
(declare-function treesit-node-child-count "treesit" (node &optional named))
(declare-function treesit-node-child "treesit" (node n &optional named))
(declare-function treesit-node-type "treesit" (node))
(declare-function treesit-node-start "treesit" (node))
(declare-function treesit-node-end "treesit" (node))
(declare-function treesit-node-text "treesit" (node &optional no-property))

(defun pele-markdown--language-p (info)
  "Return non-nil when code fence INFO identifies Mermaid or Pele."
  (and info
       (save-match-data
         (and (string-match "\\`[ \t]*{?\\.?\\([^ \t}\n]+\\)" info)
              (pele--language-p (match-string 1 info))))))

(defun pele-markdown--unindent (source indentation)
  "Remove up to INDENTATION Markdown spaces from each SOURCE line."
  (if (> indentation 0)
      (replace-regexp-in-string (format "^ \\{0,%d\\}" indentation) "" source)
    source))

(defun pele-markdown--legacy-blocks ()
  "Collect fences while respecting markdown-mode's syntax context."
  (syntax-propertize (point-max))
  (save-excursion
    (save-match-data
      (goto-char (point-min))
      (let (blocks)
        ;; Scan every language so fences shown inside another code block stay
        ;; literal, including long backtick fences unsupported by older hosts.
        (while (re-search-forward "^[ \t]*\\(`\\{3,\\}\\|~\\{3,\\}\\)\\(.*\\)$" nil t)
          (let ((begin (match-beginning 0))
                (fence (match-string-no-properties 1))
                (info (match-string-no-properties 2))
                (indent (current-indentation)))
            (unless (or (get-text-property begin 'markdown-pre)
                        (save-excursion (nth 4 (syntax-ppss begin)))
                        (and (eq (aref fence 0) ?`) (string-search "`" info)))
              (forward-line 1)
              (let* ((body (point))
                     (closed (re-search-forward
                              (format "^[ \t]*%c\\{%d,\\}[ \t]*$"
                                      (aref fence 0) (length fence))
                              nil t))
                     (body-end (if closed (match-beginning 0) (point-max)))
                     (end (if closed (progn (forward-line 1) (point)) (point-max))))
                (when (pele-markdown--language-p info)
                  (push (list :begin begin :end end :closed (and closed t)
                              :source (pele-markdown--unindent
                                       (buffer-substring-no-properties body body-end) indent))
                        blocks))
                (goto-char end)))))
        (nreverse blocks)))))

(defun pele-markdown--treesit-content (node)
  "Read code content NODE without Markdown container prefixes."
  (when node
    (let ((position (treesit-node-start node)) parts)
      (dolist (entry (treesit-query-capture node '((block_continuation) @prefix)))
        (let ((prefix (cdr entry)))
          (push (buffer-substring-no-properties position (treesit-node-start prefix)) parts)
          (setq position (treesit-node-end prefix))))
      (push (buffer-substring-no-properties position (treesit-node-end node)) parts)
      (apply #'concat (nreverse parts)))))

(defun pele-markdown--treesit-blocks ()
  "Collect fenced blocks from markdown-ts-mode's existing parser."
  (let (blocks)
    (dolist (entry (treesit-query-capture (treesit-buffer-root-node 'markdown)
                                        '((fenced_code_block) @block)))
      (let ((node (cdr entry)) info content fence fence-start (fences 0) (container-indent 0))
        (dotimes (index (treesit-node-child-count node t))
          (let ((child (treesit-node-child node index t)))
            (pcase (treesit-node-type child)
              ("info_string" (setq info (treesit-node-text child t)))
              ("code_fence_content" (setq content child))
              ("fenced_code_block_delimiter"
               (unless fence
                 (setq fence-start (save-excursion
                                     (goto-char (treesit-node-start child))
                                     (skip-chars-forward " \t" (treesit-node-end child))
                                     (point))
                       fence (buffer-substring-no-properties fence-start (treesit-node-end child))))
               (cl-incf fences)))))
        (when (pele-markdown--language-p info)
          ;; The content reader removes container prefixes. Only additional
          ;; opening fence indentation remains to be removed from the source.
          (dolist (prefix (treesit-query-capture node '((block_continuation) @prefix)))
            (setq container-indent
                  (max container-indent
                       (save-excursion (goto-char (treesit-node-end (cdr prefix)))
                                       (current-column)))))
          (let* ((indent (max 0 (- (save-excursion
                                    (goto-char fence-start) (current-column))
                                  container-indent)))
                 (source (pele-markdown--unindent
                          (or (pele-markdown--treesit-content content) "") indent)))
            ;; Some Markdown grammar versions include a closing EOF fence in
            ;; code_fence_content when no final newline follows it.
            (when (and (= fences 1) fence (= (treesit-node-end node) (point-max))
                       (string-match
                        (format "\\(?:\\`\\|\n\\)\\( \\{0,3\\}%c\\{%d,\\}[ \t]*\\)\\'"
                                (aref fence 0) (length fence))
                        source))
              (setq source (substring source 0 (match-beginning 1)) fences 2))
            (push (list :begin (save-excursion
                                 (goto-char (treesit-node-start node)) (line-beginning-position))
                        :end (treesit-node-end node) :source source :closed (= fences 2))
                  blocks)))))
    (nreverse blocks)))

(defun pele-markdown--blocks ()
  "Collect Mermaid blocks using the active Markdown major mode."
  (if (derived-mode-p 'markdown-ts-mode)
      (pele-markdown--treesit-blocks)
    (pele-markdown--legacy-blocks)))

(defun pele-markdown--source-at-point ()
  "Return the Mermaid fenced block's source at point, or nil."
  (save-excursion
    (save-restriction
      (widen)
      (let ((position (point)))
        (when-let* ((block (seq-find (lambda (block)
                                      (and (<= (plist-get block :begin) position)
                                           (< position (plist-get block :end))))
                                    (pele-markdown--blocks))))
          (plist-get block :source))))))

(defun pele-markdown--reveal-source (source)
  "Reveal SOURCE's overlay, including during incremental search."
  (overlay-put source 'invisible nil))

(defun pele-markdown--display-source (preview)
  "Update source folding for PREVIEW without parsing or rendering."
  (let ((source (overlay-get preview 'pele-source-overlay))
        (anchor (overlay-get preview 'pele-source-anchor)))
    (if (not (and pele-markdown-hide-source (overlay-get preview 'pele-closed)
                  (overlay-get preview 'pele-result)
                  (not (overlay-get preview 'pele-error))))
        (when source (pele--inline-delete-source preview))
      (save-restriction
        (widen)
        (setq pele-markdown--hide-source-active t)
        (let* ((begin (marker-position (overlay-get preview 'pele-begin)))
               (end (overlay-start preview))
               (last (if (eq (char-before end) ?\n) (1- end) end))
               (inside (lambda (position) (<= begin position last)))
               (active
                (or (and (not (and (= (point) end)
                                   (or (eq preview pele--inline-focus)
                                       (eq preview pele--inline-below))))
                         (funcall inside (point)))
                    (seq-some (lambda (window)
                                (and (not (eq window (selected-window)))
                                     (funcall inside (window-point window))))
                              (get-buffer-window-list (current-buffer) nil t))
                    (and (region-active-p)
                         (< (region-beginning) end) (> (region-end) begin))))
               (start (save-excursion (goto-char begin) (line-end-position))))
          (when (or source (not active))
            (unless source
              (setq source (make-overlay start last))
              (overlay-put source 'isearch-open-invisible #'pele-markdown--reveal-source)
              (overlay-put preview 'pele-source-overlay source)
              ;; t already hides every invisibility category; preserve that policy.
              (unless (eq buffer-invisibility-spec t)
                (add-to-list 'buffer-invisibility-spec 'pele-markdown-source)))
            (unless anchor
              (setq anchor (make-overlay begin start))
              (overlay-put anchor 'help-echo "Move point here to edit Mermaid source")
              (overlay-put preview 'pele-source-anchor anchor))
            (unless (and (= (overlay-start anchor) begin) (= (overlay-end anchor) start))
              (move-overlay anchor begin start))
            (unless (and (= (overlay-start source) start) (= (overlay-end source) last))
              (move-overlay source start last))
            (overlay-put source 'invisible (unless active 'pele-markdown-source))
            (overlay-put anchor 'display (unless active pele-markdown--source-label))))))))

(defun pele-markdown--update-source-visibility ()
  "Update folds from existing preview bounds after moving point."
  (when (or pele-markdown-hide-source pele-markdown--hide-source-active)
    (dolist (preview pele--inline-overlays)
      (pele-markdown--display-source preview))
    (setq pele-markdown--hide-source-active pele-markdown-hide-source)))

(defun pele-markdown--stop-hiding ()
  "Remove Markdown's source visibility hooks and invisibility category."
  (remove-hook 'pele--inline-display-functions #'pele-markdown--display-source t)
  (remove-hook 'post-command-hook #'pele-markdown--update-source-visibility t)
  (remove-hook 'isearch-update-post-hook #'pele-markdown--update-source-visibility t)
  (when (consp buffer-invisibility-spec)
    (setq buffer-invisibility-spec (remq 'pele-markdown-source buffer-invisibility-spec)))
  (setq pele-markdown--hide-source-active nil))

;;;###autoload
(define-minor-mode pele-markdown-mode
  "Show live SVG previews below Mermaid fenced code blocks.
Works with markdown-mode (including gfm-mode) and markdown-ts-mode.
Editing retains the last successful diagram until a new one is ready.
Previews are overlays and do not modify the Markdown file."
  :lighter " Pele"
  (if pele-markdown-mode
      (progn
        (unless (derived-mode-p 'markdown-mode 'markdown-ts-mode)
          (setq pele-markdown-mode nil)
          (user-error "Pele Markdown mode requires a Markdown buffer"))
        (condition-case err
            (progn
              (when (called-interactively-p 'interactive) (pele--ensure-module t))
              (pele--inline-enable #'pele-markdown--blocks)
              (add-hook 'pele--inline-display-functions #'pele-markdown--display-source nil t)
              (add-hook 'post-command-hook #'pele-markdown--update-source-visibility nil t)
              (add-hook 'isearch-update-post-hook #'pele-markdown--update-source-visibility nil t)
              (pele-markdown--update-source-visibility))
          (error
           (pele-markdown--stop-hiding)
           (pele--inline-disable)
           (setq pele-markdown-mode nil)
           (signal (car err) (cdr err)))))
    (when (eq pele--inline-blocks-function #'pele-markdown--blocks)
      (pele-markdown--stop-hiding)
      (pele--inline-disable))))

(provide 'pele-markdown)
;;; pele-markdown.el ends here
