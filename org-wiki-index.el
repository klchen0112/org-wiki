;;; org-wiki-index.el --- Luhmann-inspired deterministic wiki index -*- lexical-binding: t; -*-

;; Copyright (C) 2026 John Wiegley

;; Author: John Wiegley <johnw@gnu.org>
;; Keywords: outlines hypermedia tools
;; URL: https://github.com/jwiegley/dot-emacs

;; This file is distributed under the BSD 3-clause license; see the
;; LICENSE.md file in this repository for the full text.

;;; Commentary:

;; Deterministic, zero-LLM navigation index inspired by Niklas Luhmann's
;; Zettelkasten (entry points, hub ranking, keyword/alias register, and
;; local 1-hop overview / Uebersicht).  Optionally publishes a managed
;; `wiki-index.org' with no `:WIKI_KIND:' and no `:ID:' so it never
;; pollutes search, health diagnostics, Org-roam backlinks, or digest
;; graphs.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'org-element)
(require 'seq)
(require 'subr-x)
(require 'org-wiki)

(defvar org-roam-directory)
(defvar org-wiki-memory-after-mutate-hook)

(defgroup org-wiki-index nil
  "Deterministic Luhmann-inspired navigation index for org-wiki."
  :group 'org-wiki
  :prefix "org-wiki-index-")

(defcustom org-wiki-index-file "wiki-index.org"
  "Output path for the optional generated Org index file.
Relative paths resolve against `org-wiki-root'."
  :type 'string
  :group 'org-wiki-index)

(defcustom org-wiki-index-entry-threshold 80
  "Node count threshold above which `auto' switches to `entry' mode."
  :type 'natnum
  :group 'org-wiki-index)

(defcustom org-wiki-index-max-entries 40
  "Soft limit on hub and entry-point nodes returned in `entry' mode.
Representatives of disconnected components are always retained."
  :type 'natnum
  :group 'org-wiki-index)

(defcustom org-wiki-index-summary-max-chars 160
  "Maximum length of normalized single-line node summaries."
  :type 'natnum
  :group 'org-wiki-index)

(defcustom org-wiki-index-register-max-targets 4
  "Maximum entry IDs kept per term in the keyword and alias register."
  :type 'natnum
  :group 'org-wiki-index)

(defcustom org-wiki-index-register-max-terms 200
  "Maximum terms included in the keyword and alias register."
  :type 'natnum
  :group 'org-wiki-index)

(defcustom org-wiki-index-include-memory nil
  "Whether index builds include agent-memory kinds by default."
  :type 'boolean
  :group 'org-wiki-index)

(defcustom org-wiki-index-autosync-debounce 2
  "Seconds to debounce `org-wiki-index-autosync-mode' refreshes."
  :type 'number
  :group 'org-wiki-index)

(defvar org-wiki-index-last-error nil
  "Most recent error message from `org-wiki-index-refresh', or nil.")

(defvar org-wiki-index--autosync-timer nil
  "Debounce timer for `org-wiki-index-autosync-mode'.")

(defconst org-wiki-index--end "# END org-wiki-index\n"
  "Closing marker for the managed region of `wiki-index.org'.")

;;;; --- Path and text helpers ----------------------------------------

(defun org-wiki-index--output-path ()
  "Return the absolute path of the generated wiki index file."
  (expand-file-name org-wiki-index-file org-wiki-root))

(defun org-wiki-index--output-file-p (file)
  "Return non-nil when FILE refers to the generated wiki index file."
  (and file
       org-wiki-root
       (let ((target (org-wiki-index--output-path)))
         (or (equal (expand-file-name file) target)
             (and (file-exists-p file)
                  (file-exists-p target)
                  (equal (file-truename file) (file-truename target)))))))

(defun org-wiki-index--clean-line (text)
  "Collapse whitespace and newlines in TEXT to single spaces."
  (string-trim (replace-regexp-in-string "[ \t\r\n]+" " " (or text ""))))

(defun org-wiki-index--truncate-summary (text)
  "Normalize TEXT to a single line bounded by `org-wiki-index-summary-max-chars'."
  (let ((clean (org-wiki-index--clean-line text))
        (limit org-wiki-index-summary-max-chars))
    (if (<= (length clean) limit)
        clean
      (truncate-string-to-width clean limit nil nil t))))

(defun org-wiki-index--escape (text)
  "Protect Org link brackets and collapse newlines in TEXT."
  (replace-regexp-in-string
   "[][]"
   (lambda (ch) (if (equal ch "[") "［" "］"))
   (org-wiki-index--clean-line text)))

(defun org-wiki-index--entry-prop-p ()
  "Return non-nil when the node at point opts into `:WIKI_ENTRY:'."
  (when-let* ((val (org-entry-get nil "WIKI_ENTRY")))
    (let ((norm (downcase (string-trim val))))
      (and (not (string-empty-p norm))
           (not (member norm '("nil" "false" "0" "no")))))))

(defun org-wiki-index--node-aliases ()
  "Return `:ROAM_ALIASES:' at point as a list of strings, tolerating syntax errors."
  (when-let* ((raw (org-entry-get nil "ROAM_ALIASES")))
    (delq nil
          (mapcar (lambda (s)
                    (let ((trimmed (string-trim s)))
                      (unless (string-empty-p trimmed) trimmed)))
                  (ignore-errors (split-string-and-unquote raw))))))

(defun org-wiki-index--node-tags ()
  "Return deduplicated Org tags (including filetags) for the node at point."
  (delete-dups
   (mapcar (lambda (tag) (substring-no-properties tag))
           (if (org-at-heading-p)
               (org-get-tags nil nil)
             (org-get-tags (point-min) nil)))))

(defun org-wiki-index--kind-rank (kind)
  "Return sort position of canonical KIND within `org-wiki-kinds'."
  (or (cl-position kind org-wiki-kinds :test #'equal)
      (length org-wiki-kinds)))

(defun org-wiki-index--memory-kind-p (kind)
  "Return non-nil when canonical KIND belongs to `org-wiki-memory-kinds'."
  (and (member kind org-wiki-memory-kinds) t))

;;;; --- Graph collection and topology --------------------------------

(defun org-wiki-index--collect-graph (&optional include-memory)
  "Scan candidate files and return the computed wiki graph plist.
When INCLUDE-MEMORY is non-nil, include `org-wiki-memory-kinds' nodes."
  (let ((files (org-wiki--candidate-files))
        (by-id (make-hash-table :test #'equal))
        (file-aliases (make-hash-table :test #'equal))
        (raw-nodes nil))
    (dolist (file files)
      (when-let* ((buffer (or (get-file-buffer file)
                              (and (file-readable-p file)
                                   (org-wiki--node-buffer file)))))
        (with-current-buffer buffer
          (org-with-wide-buffer
           (let ((positions (org-wiki--node-positions)))
             (goto-char (point-min))
             (when (and (not (org-at-heading-p))
                        (not (org-wiki--file-node-p))
                        (not (org-entry-get nil "MEMORY_FORGOTTEN")))
               (when-let* ((fid (org-entry-get nil "ID"))
                           (first-pos (car positions))
                           (target-id (save-excursion
                                        (goto-char first-pos)
                                        (org-entry-get nil "ID"))))
                 (puthash (downcase fid) (downcase target-id) file-aliases)))
             (dolist (pos positions)
               (goto-char pos)
               (let* ((summary (org-wiki--node-at-point-summary))
                      (id (plist-get summary :id))
                      (kind (plist-get summary :kind)))
                 (when (and id
                            (or include-memory
                                (not (org-wiki-index--memory-kind-p kind))))
                   (let* ((key (downcase id))
                          (node (list :id id
                                      :key key
                                      :title (or (plist-get summary :title) id)
                                      :kind (or kind "")
                                      :file (plist-get summary :file)
                                      :summary (org-wiki-index--truncate-summary
                                                (plist-get summary :summary))
                                      :links (org-wiki--id-links-in-node)
                                      :aliases (org-wiki-index--node-aliases)
                                      :tags (org-wiki-index--node-tags)
                                      :entry-p (org-wiki-index--entry-prop-p)
                                      :out-keys nil
                                      :in-keys nil)))
                     (unless (gethash key by-id)
                       (puthash key node by-id)
                       (push node raw-nodes)))))))))))
    ;; Build normalized directed and undirected adjacency lists.
    (dolist (node raw-nodes)
      (let ((src-key (plist-get node :key))
            out-keys)
        (dolist (link (plist-get node :links))
          (let* ((raw-key (downcase link))
                 (target-key (gethash raw-key file-aliases raw-key)))
            (when (and (not (equal target-key src-key))
                       (gethash target-key by-id)
                       (not (member target-key out-keys)))
              (push target-key out-keys)
              (let ((target (gethash target-key by-id)))
                (unless (member src-key (plist-get target :in-keys))
                  (plist-put target :in-keys
                             (cons src-key (plist-get target :in-keys))))))))
        (plist-put node :out-keys out-keys)
        (plist-put node :out-degree (length out-keys))))
    (dolist (node raw-nodes)
      (plist-put node :in-degree (length (plist-get node :in-keys))))
    ;; Compute undirected connected components via BFS.
    (let ((comp-of (make-hash-table :test #'equal))
          (components nil)
          (comp-id 0))
      (dolist (start raw-nodes)
        (let ((start-key (plist-get start :key)))
          (unless (gethash start-key comp-of)
            (setq comp-id (1+ comp-id))
            (let ((queue (list start-key))
                  members)
              (puthash start-key comp-id comp-of)
              (while queue
                (let* ((curr-key (pop queue))
                       (curr (gethash curr-key by-id)))
                  (push curr members)
                  (dolist (nbr (append (plist-get curr :out-keys)
                                       (plist-get curr :in-keys)))
                    (unless (gethash nbr comp-of)
                      (puthash nbr comp-id comp-of)
                      (push nbr queue)))))
              (let ((size (length members)))
                (dolist (m members)
                  (plist-put m :component-id comp-id)
                  (plist-put m :component-size size))
                (push (list :id comp-id :size size :members members) components))))))
      (let* ((sorted (sort (copy-sequence raw-nodes) #'org-wiki-index--node-better-p))
             (comp-sorted (sort components
                                (lambda (a b)
                                  (let ((sa (plist-get a :size))
                                        (sb (plist-get b :size)))
                                    (if (/= sa sb)
                                        (> sa sb)
                                      (< (plist-get a :id) (plist-get b :id)))))))
             (orphan-count
              (cl-count-if (lambda (n)
                             (and (zerop (plist-get n :in-degree))
                                  (not (equal (plist-get n :kind) "Source-Record"))
                                  (not (org-wiki-index--memory-kind-p
                                        (plist-get n :kind)))))
                           sorted))
             (island-count (if (> (length comp-sorted) 1)
                               (1- (length comp-sorted))
                             0))
             (kind-counts (make-hash-table :test #'equal)))
        (dolist (n sorted)
          (let ((k (plist-get n :kind)))
            (puthash k (1+ (gethash k kind-counts 0)) kind-counts)))
        (list :nodes sorted
              :by-id by-id
              :file-aliases file-aliases
              :components comp-sorted
              :orphan-count orphan-count
              :island-count island-count
              :kind-counts kind-counts)))))

(defun org-wiki-index--node-better-p (a b)
  "Return non-nil if node A ranks before B by deterministic centrality."
  (let ((ea (and (plist-get a :entry-p) t))
        (eb (and (plist-get b :entry-p) t))
        (da (+ (plist-get a :in-degree) (plist-get a :out-degree)))
        (db (+ (plist-get b :in-degree) (plist-get b :out-degree)))
        (ia (plist-get a :in-degree))
        (ib (plist-get b :in-degree))
        (ta (plist-get a :title))
        (tb (plist-get b :title)))
    (cond
     ((not (eq ea eb)) ea)
     ((/= da db) (> da db))
     ((/= ia ib) (> ia ib))
     ((not (equal ta tb)) (string< ta tb))
     (t (string< (plist-get a :id) (plist-get b :id))))))

(defun org-wiki-index--node-plist (node &optional compact)
  "Serialize NODE into the public index entry plist.
When COMPACT is non-nil, omit `:summary'."
  (append (list :id (plist-get node :id)
                :title (plist-get node :title)
                :kind (plist-get node :kind)
                :in_degree (plist-get node :in-degree)
                :out_degree (plist-get node :out-degree)
                :component_size (plist-get node :component-size))
          (unless compact
            (list :summary (plist-get node :summary)))))

(defun org-wiki-index--kind-counts-alist (table)
  "Convert kind count hash TABLE to a deterministically ordered alist."
  (let ((keys (sort (hash-table-keys table)
                    (lambda (a b)
                      (let ((ra (org-wiki-index--kind-rank a))
                            (rb (org-wiki-index--kind-rank b)))
                        (if (/= ra rb) (< ra rb) (string< a b)))))))
    (mapcar (lambda (k) (cons k (gethash k table))) keys)))

(defun org-wiki-index--build-register (nodes)
  "Build the Luhmann-style keyword and alias register from NODES."
  (let ((terms (make-hash-table :test #'equal))
        (display (make-hash-table :test #'equal))
        (max-targets (max 1 org-wiki-index-register-max-targets))
        (max-terms org-wiki-index-register-max-terms))
    (dolist (node nodes)
      (dolist (raw (append (list (plist-get node :title))
                           (plist-get node :aliases)
                           (plist-get node :tags)))
        (let* ((clean (org-wiki-index--clean-line raw))
               (fold (downcase clean)))
          (when (and (> (length clean) 0)
                     (not (string-empty-p fold)))
            (unless (gethash fold display)
              (puthash fold clean display))
            (let ((existing (gethash fold terms)))
              (unless (memq node existing)
                (puthash fold (cons node existing) terms)))))))
    (let (rows)
      (maphash
       (lambda (fold matched)
         (let* ((ranked (sort (copy-sequence matched)
                              #'org-wiki-index--node-better-p))
                (top (car ranked))
                (targets (seq-take ranked max-targets)))
           (push (cons top
                       (list :term (gethash fold display)
                             :targets
                             (vconcat
                              (mapcar (lambda (n)
                                        (list :id (plist-get n :id)
                                              :title (plist-get n :title)))
                                      targets))))
                 rows)))
       terms)
      (setq rows
            (sort rows
                  (lambda (a b)
                    (let ((na (car a))
                          (nb (car b)))
                      (if (eq na nb)
                          (string< (downcase (plist-get (cdr a) :term))
                                   (downcase (plist-get (cdr b) :term)))
                        (org-wiki-index--node-better-p na nb))))))
      (vconcat (mapcar #'cdr (if (and (integerp max-terms) (>= max-terms 0))
                                 (seq-take rows max-terms)
                               rows))))))

(defun org-wiki-index--component-rep (comp)
  "Return the highest-centrality member node in component COMP."
  (car (sort (copy-sequence (plist-get comp :members))
             #'org-wiki-index--node-better-p)))

(defun org-wiki-index--build-islands (components)
  "Return disconnected island summaries for COMPONENTS beyond the largest."
  (vconcat
   (mapcar (lambda (comp)
             (let ((rep (org-wiki-index--component-rep comp)))
               (list :id (plist-get rep :id)
                     :title (plist-get rep :title)
                     :kind (plist-get rep :kind)
                     :size (plist-get comp :size))))
           (cdr components))))

(defun org-wiki-index--select-entries (graph)
  "Select Luhmann entry-point nodes from GRAPH."
  (let* ((nodes (plist-get graph :nodes))
         (components (plist-get graph :components))
         (selected (make-hash-table :test #'equal))
         entries)
    (cl-flet ((add-node (n)
                (when (and n (not (gethash (plist-get n :key) selected)))
                  (puthash (plist-get n :key) t selected)
                  (push n entries))))
      ;; 1. Explicit :WIKI_ENTRY: nodes and structural hubs.
      (dolist (n nodes)
        (when (or (plist-get n :entry-p)
                  (member (plist-get n :kind) '("Topic" "relationship")))
          (add-node n)))
      ;; 2. One highest-centrality representative per connected component.
      (dolist (comp components)
        (add-node (org-wiki-index--component-rep comp)))
      ;; 3. Fill remaining budget up to soft limit by centrality.
      (dolist (n nodes)
        (when (< (length entries) org-wiki-index-max-entries)
          (add-node n))))
    (sort entries #'org-wiki-index--node-better-p)))

(defun org-wiki-index--focus (focus-id include-memory compact)
  "Build the 1-hop local overview (Uebersicht) for FOCUS-ID.
INCLUDE-MEMORY and COMPACT control scope and summary inclusion."
  (let* ((canonical (org-wiki-canonical-id focus-id))
         (graph (org-wiki-index--collect-graph include-memory))
         (by-id (plist-get graph :by-id))
         (node (gethash (downcase canonical) by-id)))
    ;; If target is a memory node excluded by default, rebuild with memory included.
    (when (and (not node) (not include-memory))
      (setq graph (org-wiki-index--collect-graph t)
            by-id (plist-get graph :by-id)
            node (gethash (downcase canonical) by-id)))
    (unless node
      (signal 'org-wiki-error (list :not_a_wiki_node canonical)))
    (let* ((outlinks (sort (delq nil (mapcar (lambda (k) (gethash k by-id))
                                             (plist-get node :out-keys)))
                           #'org-wiki-index--node-better-p))
           (in-internal (sort (delq nil (mapcar (lambda (k) (gethash k by-id))
                                                (plist-get node :in-keys)))
                              #'org-wiki-index--node-better-p))
           (seen-in (make-hash-table :test #'equal))
           (backlinks nil))
      (dolist (src in-internal)
        (puthash (plist-get src :key) t seen-in)
        (push (org-wiki-index--node-plist src compact) backlinks))
      (dolist (bl (condition-case nil (org-wiki--backlinks canonical) (error nil)))
        (let* ((from-id (plist-get bl :from-id))
               (key (and from-id (downcase from-id))))
          (when (and key (not (gethash key seen-in)))
            (puthash key t seen-in)
            (push (append (list :id from-id
                                :title (or (plist-get bl :from-title) from-id)
                                :kind "external")
                          (unless compact
                            (list :summary "")))
                  backlinks))))
      (list :mode "focus"
            :node (org-wiki-index--node-plist node compact)
            :outlinks (vconcat (mapcar (lambda (n)
                                         (org-wiki-index--node-plist n compact))
                                       outlinks))
            :backlinks (vconcat (nreverse backlinks))))))

(cl-defun org-wiki--index (&key (mode "auto") kind focus-id compact
                                (include-memory org-wiki-index-include-memory)
                                (limit 100) (offset 0))
  "Build the deterministic Luhmann-inspired wiki index plist.
MODE is \"auto\", \"entry\", or \"full\".  When FOCUS-ID is non-nil,
return its 1-hop local overview instead.  KIND filters `full' mode
entries.  COMPACT omits summaries.  INCLUDE-MEMORY includes memory
kinds.  LIMIT and OFFSET paginate `full' mode."
  (if (and focus-id (not (string-empty-p (string-trim focus-id))))
      (org-wiki-index--focus (string-trim focus-id) include-memory compact)
    (let* ((graph (org-wiki-index--collect-graph include-memory))
           (nodes (plist-get graph :nodes))
           (components (plist-get graph :components))
           (total (length nodes))
           (req-mode (if (and (stringp mode) (not (string-empty-p mode)))
                         (downcase (string-trim mode))
                       "auto"))
           (effective-mode
            (cond ((member req-mode '("entry" "full")) req-mode)
                  ((<= total org-wiki-index-entry-threshold) "full")
                  (t "entry")))
           (filter-kind (when (and (stringp kind) (not (string-empty-p (string-trim kind))))
                          (org-wiki--canonical-kind (string-trim kind))))
           (safe-offset (max 0 (if (integerp offset) offset 0)))
           (safe-limit (max 1 (min 500 (if (integerp limit) limit 100))))
           (islands (org-wiki-index--build-islands components)))
      (pcase effective-mode
        ("entry"
         (let ((selected (org-wiki-index--select-entries graph)))
           (list :mode "entry"
                 :total_nodes total
                 :entry_count (length selected)
                 :component_count (length components)
                 :island_count (plist-get graph :island-count)
                 :orphan_count (plist-get graph :orphan-count)
                 :kind_counts (org-wiki-index--kind-counts-alist
                               (plist-get graph :kind-counts))
                 :entries (vconcat (mapcar (lambda (n)
                                             (org-wiki-index--node-plist n compact))
                                           selected))
                 :register (org-wiki-index--build-register nodes)
                 :islands islands)))
        (_
         (let* ((filtered (if filter-kind
                              (seq-filter (lambda (n)
                                            (equal (plist-get n :kind) filter-kind))
                                          nodes)
                            nodes))
                ;; In auto mode (small corpus), group by kind then centrality;
                ;; in explicit full mode, preserve deterministic centrality order.
                (ordered (if (equal req-mode "auto")
                             (sort (copy-sequence filtered)
                                   (lambda (a b)
                                     (let ((ra (org-wiki-index--kind-rank (plist-get a :kind)))
                                           (rb (org-wiki-index--kind-rank (plist-get b :kind))))
                                       (if (/= ra rb)
                                           (< ra rb)
                                         (org-wiki-index--node-better-p a b)))))
                           filtered))
                (filtered-total (length ordered))
                (page (seq-take (nthcdr safe-offset ordered) safe-limit))
                (has-more (> filtered-total (+ safe-offset (length page)))))
           (append
            (list :mode "full"
                  :total_nodes total
                  :matched_nodes filtered-total
                  :offset safe-offset
                  :limit safe-limit
                  :has_more (if has-more t :json-false)
                  :component_count (length components)
                  :island_count (plist-get graph :island-count)
                  :orphan_count (plist-get graph :orphan-count)
                  :kind_counts (org-wiki-index--kind-counts-alist
                                (plist-get graph :kind-counts))
                  :entries (vconcat (mapcar (lambda (n)
                                              (org-wiki-index--node-plist n compact))
                                            page)))
            (when (equal req-mode "auto")
              (list :register (org-wiki-index--build-register nodes)
                    :islands islands)))))))))

(defun org-wiki-index--neighbors (ids &optional limit include-memory)
  "Return up to LIMIT 1-hop Wiki neighbor IDs around IDS, ranked by centrality.
INCLUDE-MEMORY controls whether agent-memory kinds participate."
  (let* ((graph (org-wiki-index--collect-graph include-memory))
         (by-id (plist-get graph :by-id))
         (seeds (make-hash-table :test #'equal))
         (seen (make-hash-table :test #'equal))
         (candidates nil))
    (dolist (id ids)
      (puthash (downcase id) t seeds))
    (dolist (id ids)
      (when-let* ((node (gethash (downcase id) by-id)))
        (dolist (nbr-key (append (plist-get node :out-keys)
                                 (plist-get node :in-keys)))
          (when (and (not (gethash nbr-key seeds))
                     (not (gethash nbr-key seen)))
            (puthash nbr-key t seen)
            (when-let* ((nbr (gethash nbr-key by-id)))
              (push nbr candidates))))))
    (let ((ranked (mapcar (lambda (n) (plist-get n :id))
                          (sort candidates #'org-wiki-index--node-better-p))))
      (if limit (seq-take ranked limit) ranked))))

;;;; --- Org rendering ------------------------------------------------

(defun org-wiki-index--format-entry (entry)
  "Render a single index ENTRY plist as an Org bullet line."
  (let* ((id (plist-get entry :id))
         (title (org-wiki-index--escape (plist-get entry :title)))
         (kind (org-wiki-index--escape (plist-get entry :kind)))
         (in-deg (or (plist-get entry :in_degree) 0))
         (out-deg (or (plist-get entry :out_degree) 0))
         (summary (org-wiki-index--escape (plist-get entry :summary)))
         (link (org-link-make-string (concat "id:" id) title)))
    (if (string-empty-p summary)
        (format "- %s (%s · %d in / %d out)" link kind in-deg out-deg)
      (format "- %s (%s · %d in / %d out) — %s" link kind in-deg out-deg summary))))

(defun org-wiki-index--render (index)
  "Render INDEX plist as deterministic Org text without `:WIKI_KIND:' or `:ID:'."
  (let* ((mode (plist-get index :mode))
         (total (or (plist-get index :total_nodes) 0))
         (islands (append (plist-get index :islands) nil))
         (island-count (or (plist-get index :island_count) 0))
         (orphan-count (or (plist-get index :orphan_count) 0))
         (entries (append (plist-get index :entries) nil))
         (register (append (plist-get index :register) nil))
         (heading
          (if (equal mode "entry")
              (format "* Wiki Index (%d nodes, %d entry points, %d disconnected islands, %d orphans)"
                      total (length entries) island-count orphan-count)
            (format "* Wiki Index (%d nodes, %d disconnected islands, %d orphans)"
                    total island-count orphan-count)))
         sections)
    (push heading sections)
    (if (null entries)
        (push "\nNo wiki nodes found." sections)
      (if (equal mode "entry")
          (push (concat "\n** Hubs & Entry Points\n"
                        (mapconcat #'org-wiki-index--format-entry entries "\n"))
                sections)
        (let ((groups (make-hash-table :test #'equal))
              order)
          (dolist (entry entries)
            (let ((k (plist-get entry :kind)))
              (unless (gethash k groups)
                (push k order))
              (puthash k (cons entry (gethash k groups)) groups)))
          (dolist (k (nreverse order))
            (let ((items (nreverse (gethash k groups))))
              (push (format "\n** %s (%d)\n%s"
                            (org-wiki-index--escape (if (string-empty-p k) "Uncategorized" k))
                            (length items)
                            (mapconcat #'org-wiki-index--format-entry items "\n"))
                    sections))))))
    (when register
      (push (concat "\n** Keyword & Alias Register\n"
                    (mapconcat
                     (lambda (row)
                       (let* ((term (org-wiki-index--escape (plist-get row :term)))
                              (targets (append (plist-get row :targets) nil))
                              (links (mapcar (lambda (tgt)
                                               (org-link-make-string
                                                (concat "id:" (plist-get tgt :id))
                                                (org-wiki-index--escape
                                                 (plist-get tgt :title))))
                                             targets)))
                         (format "- %s -> %s" term (string-join links ", "))))
                     register "\n"))
            sections))
    (when islands
      (push (concat "\n** Disconnected Islands\n"
                    (mapconcat
                     (lambda (island)
                       (format "- %s (%s · %d nodes)"
                               (org-link-make-string
                                (concat "id:" (plist-get island :id))
                                (org-wiki-index--escape (plist-get island :title)))
                               (org-wiki-index--escape (plist-get island :kind))
                               (plist-get island :size)))
                     islands "\n"))
            sections))
    (concat (string-join (nreverse sections) "\n") "\n")))

;;;; --- Managed file publishing and autosync -------------------------

(defun org-wiki-index--parse-page (file)
  "Read FILE and validate its managed region.
Return a list (PREFIX SUFFIX HASH BODY) or nil when FILE does not exist."
  (when (file-symlink-p file)
    (error "Wiki index output is a symbolic link: %s" file))
  (when-let* ((buf (find-buffer-visiting file)))
    (when (buffer-modified-p buf)
      (error "Wiki index buffer has unsaved edits: %s" file)))
  (when (file-exists-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (unless (re-search-forward
               "^# BEGIN org-wiki-index \\([[:xdigit:]]\\{64\\}\\)\n" nil t)
        (error "Existing file is not a managed wiki index: %s" file))
      (let ((prefix (buffer-substring-no-properties (point-min) (match-beginning 0)))
            (hash (match-string 1))
            (start (point)))
        (when (string-match-p "^# END org-wiki-index$" prefix)
          (error "Ambiguous wiki index markers: %s" file))
        (unless (re-search-forward (concat "^" org-wiki-index--end) nil t)
          (error "Missing closing wiki index marker: %s" file))
        (let* ((end (match-beginning 0))
               (suffix (buffer-substring-no-properties (point) (point-max)))
               (body (buffer-substring-no-properties start end)))
          (when (string-match-p "^# BEGIN org-wiki-index " suffix)
            (error "Ambiguous wiki index markers: %s" file))
          (unless (equal hash (secure-hash 'sha256 body))
            (error "Wiki index managed region was edited: %s" file))
          (list prefix suffix hash body))))))

(defun org-wiki-index--write-atomic (file content)
  "Write CONTENT atomically to FILE via a temporary file in the same directory."
  (let* ((dir (file-name-directory file))
         (tmp (make-temp-file (expand-file-name ".wiki-index-" dir)))
         (coding-system-for-write 'utf-8-unix))
    (unwind-protect
        (progn
          (make-directory dir t)
          (write-region content nil tmp nil 'silent)
          (when (file-exists-p file)
            (set-file-modes tmp (file-modes file)))
          (rename-file tmp file t))
      (when (file-exists-p tmp)
        (delete-file tmp)))))

;;;###autoload
(defun org-wiki-index-refresh ()
  "Deterministically regenerate `wiki-index.org' under `org-wiki-root'.
The generated file omits `:WIKI_KIND:' and `:ID:' so it never pollutes
search, health checks, Org-roam backlinks, or digest graphs.
Return `written' if updated or `unchanged' if already current."
  (interactive)
  (condition-case err
      (let* ((file (org-wiki-index--output-path))
             (page (org-wiki-index--parse-page file))
             (index (org-wiki--index :mode "auto"
                                     :include-memory org-wiki-index-include-memory))
             (body (org-wiki-index--render index))
             (hash (secure-hash 'sha256 body)))
        (if (and page (equal hash (nth 2 page)))
            (progn
              (setq org-wiki-index-last-error nil)
              'unchanged)
          (let ((create-lockfiles t))
            (cl-letf (((symbol-function 'ask-user-about-lock)
                       (lambda (&rest _)
                         (error "Another process holds the lock on %s" file))))
              (lock-file file))
            (unwind-protect
                (let* ((prefix (or (car page) "#+title: Wiki Index\n\n"))
                       (suffix (or (nth 1 page) ""))
                       (content (concat prefix
                                        "# BEGIN org-wiki-index " hash "\n"
                                        body
                                        org-wiki-index--end
                                        suffix)))
                  (when (and page (not (equal page (org-wiki-index--parse-page file))))
                    (error "Wiki index changed during refresh: %s" file))
                  (org-wiki-index--write-atomic file content)
                  (when-let* ((buf (find-buffer-visiting file)))
                    (unless (buffer-modified-p buf)
                      (with-current-buffer buf
                        (revert-buffer t t t)))))
              (unlock-file file)))
          (setq org-wiki-index-last-error nil)
          'written))
    (error
     (setq org-wiki-index-last-error (error-message-string err))
     (signal (car err) (cdr err)))))

(defun org-wiki-index--autosync-run ()
  "Run a background index refresh, recording errors without re-queuing."
  (setq org-wiki-index--autosync-timer nil)
  (condition-case err
      (org-wiki-index-refresh)
    (error
     (setq org-wiki-index-last-error (error-message-string err))
     (message "org-wiki-index: %s" org-wiki-index-last-error))))

(defun org-wiki-index--autosync-schedule ()
  "Schedule a debounced refresh of `wiki-index.org'."
  (when (timerp org-wiki-index--autosync-timer)
    (cancel-timer org-wiki-index--autosync-timer))
  (setq org-wiki-index--autosync-timer
        (run-at-time (max 0 org-wiki-index-autosync-debounce)
                     nil #'org-wiki-index--autosync-run)))

(defun org-wiki-index--autosync-saved ()
  "Trigger a debounced refresh when a local corpus Org file is saved."
  (when (and buffer-file-name
             (derived-mode-p 'org-mode)
             (string-suffix-p ".org" buffer-file-name)
             (not (file-remote-p buffer-file-name))
             (not (org-wiki-index--output-file-p buffer-file-name))
             (or (and org-wiki-root
                      (file-in-directory-p buffer-file-name org-wiki-root))
                 (and (bound-and-true-p org-roam-directory)
                      (file-in-directory-p buffer-file-name org-roam-directory))))
    (org-wiki-index--autosync-schedule)))

(defun org-wiki-index--autosync-mutated (_file _op)
  "Trigger a debounced refresh after memory mutations when memory is indexed."
  (when org-wiki-index-include-memory
    (org-wiki-index--autosync-schedule)))

;;;###autoload
(define-minor-mode org-wiki-index-autosync-mode
  "Automatically refresh `wiki-index.org' after relevant saves.
Refreshes are deterministic, debounced, and never write `:WIKI_KIND:'
or `:ID:' properties."
  :global t
  :group 'org-wiki-index
  (when (timerp org-wiki-index--autosync-timer)
    (cancel-timer org-wiki-index--autosync-timer)
    (setq org-wiki-index--autosync-timer nil))
  (if org-wiki-index-autosync-mode
      (progn
        (add-hook 'after-save-hook #'org-wiki-index--autosync-saved)
        (add-hook 'org-wiki-memory-after-mutate-hook #'org-wiki-index--autosync-mutated))
    (remove-hook 'after-save-hook #'org-wiki-index--autosync-saved)
    (remove-hook 'org-wiki-memory-after-mutate-hook #'org-wiki-index--autosync-mutated)))

(provide 'org-wiki-index)
;;; org-wiki-index.el ends here
