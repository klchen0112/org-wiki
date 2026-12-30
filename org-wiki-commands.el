;;; org-wiki-commands.el --- Interactive commands for org-wiki -*- lexical-binding: t; -*-

;; Copyright (C) 2026 John Wiegley

;; Author: John Wiegley <johnw@gnu.org>
;; Keywords: outlines hypermedia
;; URL: https://github.com/jwiegley/dot-emacs

;; This file is distributed under the BSD 3-clause license; see the
;; LICENSE.md file in this repository for the full text.

;;; Commentary:

;; Interactive front-ends for the org-wiki data core.  `consult' and
;; `embark' are optional: this file loads and works without them
;; (plain `completing-read', no preview, no embark menu), so the
;; headless MCP Emacs never pulls in UI packages.  With consult
;; loaded, the picker previews each candidate node as the selection
;; moves; with embark, candidates and id: links at point gain an
;; action menu.  Kind and summary annotations are built into the
;; completion table itself and need no extra package.
;;
;; This file holds the shared candidate layer (enumerate, read,
;; visit) and the interactive commands built on top of it.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'org-wiki)
(require 'org-wiki-health)
(require 'org-wiki-index)

(declare-function consult--read "ext:consult")
(declare-function consult--jump-preview "ext:consult")

;;;; --- Candidate layer --------------------------------------------

(defun org-wiki--node-at-point-plist ()
  "Return the summary plist of the node at point, plus `:point'."
  (append (org-wiki--node-at-point-summary) (list :point (point))))

(defun org-wiki--all-nodes ()
  "Return a list of plists, one per wiki node across the candidate files.
Each plist has keys :id :title :kind :file :point :summary.  This is
the embedding-free enumeration; it never contacts the semantic backend."
  (org-wiki--select-nodes (org-wiki--candidate-files)
                          #'org-wiki--node-at-point-plist))

(defun org-wiki--read (prompt nodes)
  "Use PROMPT to read one of NODES in the minibuffer.
Return the chosen node's plist, or nil when NODES is empty.
Candidate strings carry their node on the `org-wiki-node' text property
\(for embark) and are mapped back through an alist (robust to
property-stripping completion UIs).  Duplicate titles get a faded
suffix derived from the node id plus a counter, so every display
string is unique.  When consult is loaded, the read goes through
`consult--read' with a live preview of the candidate node (see
`org-wiki--consult-read'); otherwise plain `completing-read'."
  (when nodes
    (let ((seen (make-hash-table :test #'equal))
          cands alist)
      (dolist (node nodes)
        (let* ((title (or (plist-get node :title) "?"))
               (id (plist-get node :id))
               (n 0)
               (disp title))
          (while (gethash disp seen)
            (setq n (1+ n))
            (setq disp
                  (concat title "  "
                          (propertize
                           (if (> (length id) 0)
                               (format "%s·%d"
                                       (substring id 0 (min 8 (length id))) n)
                             (number-to-string n))
                           'face 'shadow))))
          (puthash disp t seen)
          (setq disp (propertize disp 'org-wiki-node node))
          (push disp cands)
          (push (cons (substring-no-properties disp) node) alist)))
      (setq cands (nreverse cands))
      (if (and (featurep 'consult) (fboundp 'consult--read))
          (org-wiki--consult-read prompt cands alist)
        (cdr (assoc (completing-read prompt
                                     (org-wiki--completion-table cands)
                                     nil t)
                    alist))))))

(defun org-wiki--completion-table (candidates)
  "Return a completion table over CANDIDATES with node metadata."
  (lambda (string pred action)
    (if (eq action 'metadata)
        '(metadata (category . org-wiki-node)
                   (affixation-function . org-wiki--affixate))
      (complete-with-action action candidates string pred))))

(defun org-wiki--affixate (cands)
  "Affixation function: suffix each of CANDS with its kind and summary."
  (mapcar
   (lambda (c)
     (let* ((node (get-text-property 0 'org-wiki-node c))
            (kind (or (plist-get node :kind) ""))
            (summary (replace-regexp-in-string
                      "[ \t\n]+" " " (or (plist-get node :summary) ""))))
       (list c ""
             (concat "  "
                     (propertize (format "%-11s" kind) 'face 'font-lock-type-face)
                     " "
                     (propertize (truncate-string-to-width summary 64)
                                 'face 'completions-annotations)))))
   cands))

(defun org-wiki--visit (node &optional other-window)
  "Visit NODE at its file or heading, in another window if OTHER-WINDOW."
  (let* ((id (plist-get node :id))
         (file (or (plist-get node :file)
                   (and id (org-wiki--locate-id id)))))
    (unless (and file (file-exists-p file))
      (user-error "org-wiki: Cannot locate node %s"
                  (or id (plist-get node :title) "?")))
    (let ((buf (find-file-noselect file)))
      (if other-window (pop-to-buffer buf) (pop-to-buffer-same-window buf))
      (with-current-buffer buf
        (widen)
        (org-wiki--goto-candidate node)
        (when (org-at-heading-p) (org-fold-show-context 'org-goto))
        (recenter)))))

(defun org-wiki--goto-candidate (node)
  "Move to NODE in the current widened file, including non-wiki backlinks."
  (unless (when-let* ((id (plist-get node :id)))
            (condition-case nil (org-wiki--goto-id id)
              (org-wiki-error nil)))
    (goto-char (or (plist-get node :point) (point-min)))))

(defun org-wiki--target-at-point ()
  "Return (ID BEG . END) for an id: link or the enclosing wiki node."
  (when (derived-mode-p 'org-mode)
    (let ((ctx (org-element-context)))
      (cond
       ((and (eq (org-element-type ctx) 'link)
             (string= (org-element-property :type ctx) "id"))
        (cons (org-element-property :path ctx)
              (cons (org-element-property :begin ctx)
                    (- (org-element-property :end ctx)
                       (or (org-element-property :post-blank ctx) 0)))))
       (t
        (org-with-wide-buffer
         (when (and (org-wiki--goto-owner) (org-entry-get nil "ID"))
           (cons (org-entry-get nil "ID")
                 (cons (point) (line-end-position))))))))))

(defun org-wiki--id-at-point ()
  "Return the id: link at point or the ID of the enclosing wiki node.
Return nil when point is on neither, or when not in an Org buffer."
  (car (org-wiki--target-at-point)))

(defun org-wiki--read-id (prompt)
  "Return a wiki node id from point, or read one with PROMPT.
Prefers an id: link or the enclosing wiki node at point; with
neither, prompt with the full node picker.  Return nil when the
picker has no nodes to offer."
  (or (org-wiki--id-at-point)
      (plist-get (org-wiki--read prompt (org-wiki--all-nodes)) :id)))

;;;; --- Commands ---------------------------------------------------

;;;###autoload
(defun org-wiki-find (&optional other-window)
  "Pick a wiki node and visit it.
With prefix arg OTHER-WINDOW, use another window."
  (interactive "P")
  (let ((node (org-wiki--read "Wiki node: " (org-wiki--all-nodes))))
    (when node (org-wiki--visit node other-window))))

;;;###autoload
(defun org-wiki-search (query &optional literal)
  "Search wiki nodes for QUERY and visit a chosen result.
Use `org-wiki-search-backend' through `org-wiki--search', with literal
fallback on backend failures.  With a prefix arg (LITERAL non-nil),
skip all external search backends.  A slow backend is interruptible
with \\[keyboard-quit]."
  (interactive "sWiki search: \nP")
  (let ((results (if literal
                     (seq-take (org-wiki--text-search
                                query (org-wiki--candidate-files))
                               100)
                   (org-wiki--search query 100))))
    (if (null results)
        (message "org-wiki: no matches for %S" query)
      (let ((node (org-wiki--read (format "Wiki (%s): " query) results)))
        (when node (org-wiki--visit node))))))

;;;###autoload
(defun org-wiki-backlinks (&optional id)
  "Visit a node that links to the wiki node ID.
Interactively, ID defaults to the node at point (an id: link or the
enclosing wiki node); with none, prompt for a node."
  (interactive)
  (let ((id (or id (org-wiki--read-id "Backlinks to: "))))
    (unless id (user-error "org-wiki: No node specified"))
    (let ((links (org-wiki--backlinks id)))
      (if (null links)
          (message "org-wiki: no backlinks to %s" id)
        (let* ((nodes (mapcar (lambda (bl)
                                ;; :file lets `org-wiki--visit' reach
                                ;; linkers outside the wiki tree without
                                ;; an org-id locations lookup.
                                (list :id (plist-get bl :from-id)
                                      :title (plist-get bl :from-title)
                                      :file (plist-get bl :from-file)))
                              links))
               (node (org-wiki--read "Backlink: " nodes)))
          (when node (org-wiki--visit node)))))))

;;;###autoload
(defun org-wiki-show-metadata (&optional id)
  "Show the property drawer of the wiki node ID in a transient buffer.
Interactively, ID defaults to the node at point, else prompts.  Hash
properties are already stripped by `org-wiki-node-metadata'."
  (interactive)
  (let ((id (or id (org-wiki--read-id "Metadata for: "))))
    (unless id (user-error "org-wiki: No node specified"))
    (let ((meta (org-wiki-node-metadata id)))
      (with-current-buffer (get-buffer-create "*org-wiki-metadata*")
        (let ((inhibit-read-only t))
          (erase-buffer)
          (cl-loop for (k v) on meta by #'cddr
                   do (insert (format "%-14s %s\n"
                                      (substring (symbol-name k) 1) v)))
          (goto-char (point-min)))
        (special-mode)
        (display-buffer (current-buffer))))))

;;;###autoload
(defun org-wiki-index (&optional include-memory)
  "Show the deterministic Luhmann-inspired wiki index in `*org-wiki-index*'.
With prefix arg INCLUDE-MEMORY, include agent-memory kinds."
  (interactive "P")
  (let* ((show-memory (or (and include-memory t) org-wiki-index-include-memory))
         (index (org-wiki--index :mode "auto" :include-memory show-memory))
         (text (org-wiki-index--render index))
         (buffer (get-buffer-create "*org-wiki-index*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert text)
        (goto-char (point-min)))
      (unless (derived-mode-p 'org-mode)
        (org-mode))
      (read-only-mode 1)
      (local-set-key (kbd "g") (lambda () (interactive) (org-wiki-index show-memory)))
      (local-set-key (kbd "q") #'quit-window))
    (display-buffer buffer)
    index))

;;;###autoload
(defun org-wiki-health ()
  "Show a deterministic structural health report for the wiki.

This checks identity, canonical links, provenance and connectivity without
calling an LLM or modifying files."
  (interactive)
  (let* ((report (org-wiki--health))
         (issues (append (plist-get report :issues) nil))
         (buffer (get-buffer-create "*org-wiki-health*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (format "Wiki health: %d nodes, %d issues\n\n"
                        (plist-get report :node-count)
                        (plist-get report :issue-count)))
        (if issues
            (dolist (issue issues)
              (insert (format "[%s] %s — %s\n  %s\n"
                              (plist-get issue :severity)
                              (plist-get issue :code)
                              (or (plist-get issue :title) "<untitled>")
                              (plist-get issue :detail)))
              (when-let* ((file (plist-get issue :file)))
                (insert (format "  %s\n" file)))
              (insert "\n"))
          (insert "No structural issues found.\n"))
        (goto-char (point-min)))
      (special-mode))
    (display-buffer buffer)
    report))

;;;; --- consult integration (optional) -----------------------------

(defun org-wiki--consult-read (prompt cands alist)
  "Select from CANDS with PROMPT via `consult--read', previewing nodes.
ALIST maps each candidate string to its node plist; the chosen
node's plist is returned.  As the selection moves, the candidate
node's heading is shown in the originating window and restored
afterwards (see `org-wiki--preview-state').  Only called once
consult is loaded."
  (consult--read (org-wiki--completion-table cands)
                 :prompt prompt
                 :require-match t
                 :category 'org-wiki-node
                 :lookup (lambda (cand &rest _) (cdr (assoc cand alist)))
                 :state (org-wiki--preview-state)))

(defun org-wiki--preview-state ()
  "Return a consult state function that previews wiki nodes.
The returned function receives the looked-up node plist as its
preview candidate (`org-wiki--consult-read''s :lookup resolves
candidate strings before consult hands them to the state function)
and delegates to `consult--jump-preview' with a marker at the node's
heading.  Nodes that cannot be located preview nothing rather than
erroring.  No jump happens on exit: the calling command decides
whether and how to visit the selected node."
  (let ((jump (consult--jump-preview)))
    (lambda (action cand)
      (funcall jump action
               (and (eq action 'preview)
                    cand
                    (org-wiki--preview-marker cand))))))

(defun org-wiki--preview-marker (node)
  "Return a marker at NODE's file or heading for previewing, or nil.
Reuses or opens the node's file buffer; opened buffers are fully
initialized and left live, so repeated previews and later visits are
cheap.  Degrades to nil — no preview —
when NODE has no :file and `org-wiki--locate-id' cannot find its id
\(backlink plists from outside the corpus may carry only :id)."
  (let* ((id (plist-get node :id))
         (file (or (plist-get node :file)
                   (and id (org-wiki--locate-id id)))))
    (when (and file (file-exists-p file))
      (with-current-buffer (org-wiki--node-buffer file)
        (org-with-wide-buffer
         (org-wiki--goto-candidate node)
         (point-marker))))))

;;;; --- embark integration (optional) ------------------------------

(defvar embark-keymap-alist)
(defvar embark-target-finders)
(defvar embark-transformer-alist)

(defun org-wiki--embark-node (cand)
  "Resolve embark CAND (a candidate string or a bare id) to a node plist.
Return nil for empty input; the visit and link actions then signal
`user-error', while the backlink and metadata actions fall back to
prompting for a node."
  (and (stringp cand) (> (length cand) 0)
       (or (get-text-property 0 'org-wiki-node cand)
           (list :id cand))))

(defun org-wiki--embark-transform (type target)
  "Rewrite embark TARGET of type TYPE to the wiki node id it carries.
Embark computes minibuffer targets from the completion table's
propertized candidate strings but strips text properties when
injecting the target into an action, so an action would otherwise
receive the display title rather than anything resolvable.
Rewriting the target to the node's id here, while the property is
still attached, means every action receives a bare id —
`org-wiki--embark-node''s fallback.  Targets without the property
\(at-point targets are already bare ids) pass through unchanged."
  (cons type
        (or (and (stringp target) (> (length target) 0)
                 (plist-get (get-text-property 0 'org-wiki-node target) :id))
            target)))

(defun org-wiki--title-of (id)
  "Return the title of the node with ID, or ID itself if unknown.
Scans every candidate file via `org-wiki--all-nodes'; do not call in a loop."
  (or (cl-loop for n in (org-wiki--all-nodes)
               when (equal (plist-get n :id) id) return (plist-get n :title))
      id))

(defun org-wiki--node-link (node)
  "Return an Org id: link string for NODE.
Signal `user-error' when NODE is nil or carries no id, rather than
rendering a malformed [[id:nil][nil]] link."
  (let ((id (plist-get node :id)))
    (unless id
      (user-error "org-wiki: No node id to link to"))
    (format "[[id:%s][%s]]" id
            (or (plist-get node :title) (org-wiki--title-of id)))))

(defun org-wiki-embark-visit (cand)
  "Visit the wiki node named by embark CAND."
  (interactive "sNode: ")
  (org-wiki--visit (org-wiki--embark-node cand)))

(defun org-wiki-embark-visit-other (cand)
  "Visit the wiki node named by embark CAND in another window."
  (interactive "sNode: ")
  (org-wiki--visit (org-wiki--embark-node cand) t))

(defun org-wiki-embark-copy-link (cand)
  "Copy an Org id: link to the wiki node named by embark CAND."
  (interactive "sNode: ")
  (let ((link (org-wiki--node-link (org-wiki--embark-node cand))))
    (kill-new link)
    (message "Copied %s" link)))

(defun org-wiki-embark-insert-link (cand)
  "Insert an Org id: link to the wiki node named by embark CAND."
  (interactive "sNode: ")
  (insert (org-wiki--node-link (org-wiki--embark-node cand))))

(defun org-wiki-embark-backlinks (cand)
  "Show backlinks for the wiki node named by embark CAND."
  (interactive "sNode: ")
  (org-wiki-backlinks (plist-get (org-wiki--embark-node cand) :id)))

(defun org-wiki-embark-metadata (cand)
  "Show metadata for the wiki node named by embark CAND."
  (interactive "sNode: ")
  (org-wiki-show-metadata (plist-get (org-wiki--embark-node cand) :id)))

(defvar org-wiki-node-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'org-wiki-embark-visit)
    (define-key map "v" #'org-wiki-embark-visit)
    (define-key map "o" #'org-wiki-embark-visit-other)
    (define-key map "w" #'org-wiki-embark-copy-link)
    (define-key map "i" #'org-wiki-embark-insert-link)
    (define-key map "b" #'org-wiki-embark-backlinks)
    (define-key map "m" #'org-wiki-embark-metadata)
    map)
  "Embark action keymap for `org-wiki-node' targets.
RET defaults to visiting the node.")

(defun org-wiki--embark-target-at-point ()
  "Embark target finder: an id: link or wiki heading at point.
Return (org-wiki-node ID BEG . END) where BEG..END is the extent of
the link, or of the heading line, so embark highlights the real
target."
  (let ((target (org-wiki--target-at-point)))
    (when target
      (cons 'org-wiki-node target))))

(defun org-wiki--setup-embark ()
  "Register the wiki keymap, target finder and transformer with embark.
Run once embark loads; safe to call repeatedly.  The transformer is
what guarantees actions get a node id rather than a display title —
see `org-wiki--embark-transform'."
  (add-to-list 'embark-keymap-alist '(org-wiki-node . org-wiki-node-map))
  (add-to-list 'embark-target-finders #'org-wiki--embark-target-at-point)
  (add-to-list 'embark-transformer-alist
               '(org-wiki-node . org-wiki--embark-transform)))

;; Defer the embark hookup until embark itself loads, without a literal
;; `with-eval-after-load' form (which package-lint forbids in packages):
;; call `eval-after-load' indirectly so the integration stays a soft,
;; load-order-independent dependency.
(funcall #'eval-after-load 'embark #'org-wiki--setup-embark)

;;;; --- Prefix keymap (unbound; the user binds it) -----------------

;;;###autoload (autoload 'org-wiki-command-map "org-wiki-commands" nil t 'keymap)
(defvar org-wiki-command-map
  (let ((map (make-sparse-keymap)))
    (define-key map "s" #'org-wiki-search)
    (define-key map "f" #'org-wiki-find)
    (define-key map "b" #'org-wiki-backlinks)
    (define-key map "m" #'org-wiki-show-metadata)
    (define-key map "i" #'org-wiki-index)
    (define-key map "h" #'org-wiki-health)
    map)
  "Prefix keymap for org-wiki commands.
The symbol also carries the keymap in its function cell (matching
the autoload cookie above), so binding the quoted symbol works both
before and after this file loads:

  (keymap-set global-map \"C-c w\" \\='org-wiki-command-map)")

;; Honor the autoload cookie's promise of a function-cell keymap: the
;; deferred `(autoload ... 'keymap)' path errors at the keystroke if
;; loading this file leaves the symbol's function cell empty.
(fset 'org-wiki-command-map org-wiki-command-map)

(provide 'org-wiki-commands)
;;; org-wiki-commands.el ends here
