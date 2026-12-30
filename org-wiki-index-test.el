;;; org-wiki-index-test.el --- Tests for org-wiki-index -*- lexical-binding: t; -*-

;; Copyright (C) 2026 John Wiegley

;;; Commentary:

;; Exercise Luhmann-inspired deterministic index construction, hub
;; ranking, connected components, keyword/alias register limits,
;; 1-hop local overview (Uebersicht), MCP `wiki_index', zero-pollution
;; disk publishing, and debounced autosync.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'json)
(require 'org-wiki)
(require 'org-wiki-health)
(require 'org-wiki-index)
(require 'org-wiki-mcp)

(defmacro org-wiki-index-test--with-wiki (&rest body)
  "Run BODY against an isolated temporary wiki directory."
  (declare (indent 0) (debug t))
  `(let* ((org-wiki-root (make-temp-file "org-wiki-idx-" t))
          (org-roam-directory org-wiki-root)
          (org-roam-db-location (expand-file-name "nonexistent.db" org-wiki-root))
          (org-id-locations (make-hash-table :test #'equal))
          (org-id-locations-file (expand-file-name "ids" org-wiki-root))
          (org-wiki--id-last-refresh 0)
          (org-wiki-search-backend 'text)
          (org-wiki-qmd-enabled nil)
          (org-wiki-index-file "wiki-index.org")
          (org-wiki-index-include-memory nil)
          (org-wiki-index-entry-threshold 80)
          (org-wiki-index-max-entries 40)
          (org-wiki-index-summary-max-chars 160)
          (org-wiki-index-register-max-targets 4)
          (org-wiki-index-register-max-terms 200)
          (org-wiki-index-autosync-debounce 0.05)
          (org-wiki-index-last-error nil)
          (org-wiki-index-autosync-mode nil))
     (unwind-protect
         (progn ,@body)
       (when (timerp org-wiki-index--autosync-timer)
         (cancel-timer org-wiki-index--autosync-timer)
         (setq org-wiki-index--autosync-timer nil))
       (remove-hook 'after-save-hook #'org-wiki-index--autosync-saved)
       (remove-hook 'org-wiki-memory-after-mutate-hook #'org-wiki-index--autosync-mutated)
       (dolist (buf (buffer-list))
         (when-let* ((file (buffer-file-name buf)))
           (when (file-in-directory-p file org-wiki-root)
             (with-current-buffer buf (set-buffer-modified-p nil))
             (kill-buffer buf))))
       (delete-directory org-wiki-root t))))

(defun org-wiki-index-test--write (relpath content &optional id)
  "Write CONTENT to RELPATH under `org-wiki-root', recording optional ID."
  (let ((file (expand-file-name relpath org-wiki-root)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (insert content))
    (when id
      (puthash id file org-id-locations))
    file))

(defun org-wiki-index-test--populate-sample ()
  "Populate a multi-component wiki fixture with aliases, tags, and a memory node."
  (org-wiki-index-test--write
   "hub.org"
   ":PROPERTIES:
:ID: hub-1
:WIKI_KIND: Topic
:ROAM_ALIASES: \"Storage Hub\" \"Core [Map]\"
:END:
#+title: Storage Hub
#+filetags: :systems:storage:

* Summary
Central overview of storage, linking [[id:cas-1][CAS]] and [[id:file-alias-1][Alias Target]].
"
   "hub-1")
  (org-wiki-index-test--write
   "cas.org"
   "* Content-Addressed Storage :storage:
:PROPERTIES:
:ID: cas-1
:WIKI_KIND: Concept
:ROAM_ALIASES: \"CAS\" \"broken quote
:END:

** Summary
Content-addressed storage names data by hash.  Related to [[id:hub-1][Hub]] and [[id:ent-1][ACP]].
"
   "cas-1")
  (org-wiki-index-test--write
   "acp.org"
   "* ACP
:PROPERTIES:
:ID: ent-1
:WIKI_KIND: Entity
:ROAM_ALIASES: \"Agent Client Protocol\"
:WIKI_ENTRY: t
:END:

** Summary
Agent Client Protocol connects editors to agents.
"
   "ent-1")
  ;; Legacy two-ID file: file ID aliases the first wiki heading.
  (org-wiki-index-test--write
   "legacy.org"
   ":PROPERTIES:
:ID: file-alias-1
:END:
#+title: Legacy Wrapper

* Alias Target
:PROPERTIES:
:ID: target-1
:WIKI_KIND: Concept
:END:

** Summary
Reached through a legacy file alias.
"
   "file-alias-1")
  (puthash "target-1" (expand-file-name "legacy.org" org-wiki-root) org-id-locations)
  ;; Disconnected island of two mutually linked nodes.
  (org-wiki-index-test--write
   "island-a.org"
   "* Island A
:PROPERTIES:
:ID: isl-a
:WIKI_KIND: Concept
:END:

** Summary
Links only to [[id:isl-b][Island B]].
"
   "isl-a")
  (org-wiki-index-test--write
   "island-b.org"
   "* Island B
:PROPERTIES:
:ID: isl-b
:WIKI_KIND: Concept
:END:

** Summary
Links only to [[id:isl-a][Island A]].
"
   "isl-b")
  ;; Unreferenced Source-Record.
  (org-wiki-index-test--write
   "src.org"
   "* Paper One
:PROPERTIES:
:ID: src-1
:WIKI_KIND: Source-Record
:ROAM_REFS: https://example.com/paper
:RETRIEVED: 2026-12-29
:END:

** Summary
Source summary.
"
   "src-1")
  ;; Agent memory node (excluded by default).
  (org-wiki-index-test--write
   "agent-memory/project/mem-1.org"
   ":PROPERTIES:
:ID: mem-1
:WIKI_KIND: 道
:MEMORY_SCOPE: project
:MEMORY_SOURCE: test
:END:
#+title: Project Principle

* Summary
Use deterministic indexes.
"
   "mem-1"))

(ert-deftest org-wiki-index-test-topology-and-modes ()
  (org-wiki-index-test--with-wiki
   (org-wiki-index-test--populate-sample)
   ;; Default auto mode on small corpus returns full entries + register + islands.
   (let* ((idx (org-wiki--index :mode "auto"))
          (entries (append (plist-get idx :entries) nil))
          (ids (mapcar (lambda (e) (plist-get e :id)) entries)))
     (should (equal (plist-get idx :mode) "full"))
     (should (= 7 (plist-get idx :total_nodes)))
     (should-not (member "mem-1" ids))
     (should (member "target-1" ids))
     (should (= 3 (plist-get idx :component_count)))
     (should (= 2 (plist-get idx :island_count)))
     ;; Verify legacy file alias edge reached target-1.
     (let ((target (seq-find (lambda (e) (equal (plist-get e :id) "target-1")) entries)))
       (should (= 1 (plist-get target :in_degree))))
     ;; Register tolerates malformed ROAM_ALIASES and includes valid aliases/tags.
     (let ((terms (mapcar (lambda (r) (downcase (plist-get r :term)))
                          (append (plist-get idx :register) nil))))
       (should (member "agent client protocol" terms))
       (should (member "storage" terms))))
   ;; Explicit include-memory includes the memory node.
   (let ((idx (org-wiki--index :mode "auto" :include-memory t)))
     (should (= 8 (plist-get idx :total_nodes))))
   ;; Auto switches to entry mode when exceeding threshold.
   (let* ((org-wiki-index-entry-threshold 3)
          (org-wiki-index-max-entries 2)
          (idx (org-wiki--index :mode "auto"))
          (entries (append (plist-get idx :entries) nil))
          (ids (mapcar (lambda (e) (plist-get e :id)) entries)))
     (should (equal (plist-get idx :mode) "entry"))
     ;; :WIKI_ENTRY: node comes first; Topic and component reps are retained.
     (should (equal (car ids) "ent-1"))
     (should (member "hub-1" ids))
     (should (or (member "isl-a" ids) (member "isl-b" ids)))
     (should (member "src-1" ids)))
   ;; Full mode filtering, compact, pagination.
   (let* ((idx (org-wiki--index :mode "full" :kind "Concept" :compact t :limit 2 :offset 1))
          (entries (append (plist-get idx :entries) nil)))
     (should (equal (plist-get idx :mode) "full"))
     (should (= 4 (plist-get idx :matched_nodes)))
     (should (= 2 (length entries)))
     (should (eq t (plist-get idx :has_more)))
     (should-not (plist-member (car entries) :summary)))))

(ert-deftest org-wiki-index-test-register-caps ()
  (org-wiki-index-test--with-wiki
   (dotimes (i 6)
     (org-wiki-index-test--write
      (format "n%d.org" i)
      (format "* Node %d :shared:\n:PROPERTIES:\n:ID: n-%d\n:WIKI_KIND: Concept\n:END:\n\n** Summary\nS%d.\n"
              i i i)
      (format "n-%d" i)))
   (let* ((org-wiki-index-register-max-targets 4)
          (org-wiki-index-register-max-terms 3)
          (idx (org-wiki--index :mode "entry"))
          (reg (append (plist-get idx :register) nil)))
     (should (<= (length reg) 3)))
   (let* ((org-wiki-index-register-max-targets 4)
          (org-wiki-index-register-max-terms 200)
          (idx (org-wiki--index :mode "entry"))
          (shared (seq-find (lambda (r) (equal (downcase (plist-get r :term)) "shared"))
                            (append (plist-get idx :register) nil))))
     (should shared)
     (should (= 4 (length (plist-get shared :targets)))))))

(ert-deftest org-wiki-index-test-focus-overview ()
  (org-wiki-index-test--with-wiki
   (org-wiki-index-test--populate-sample)
   (cl-letf (((symbol-function 'org-wiki--backlinks)
              (lambda (id)
                (when (equal id "cas-1")
                  (list (list :from-id "ext-1" :from-title "External Note" :from-file "/tmp/ext.org")
                        (list :from-id "hub-1" :from-title "Storage Hub" :from-file "hub.org"))))))
     (let* ((focus (org-wiki--index :focus-id "cas-1"))
            (out-ids (mapcar (lambda (n) (plist-get n :id))
                             (append (plist-get focus :outlinks) nil)))
            (back-ids (mapcar (lambda (n) (plist-get n :id))
                              (append (plist-get focus :backlinks) nil))))
       (should (equal (plist-get focus :mode) "focus"))
       (should (equal (plist-get (plist-get focus :node) :id) "cas-1"))
       (should (member "hub-1" out-ids))
       (should (member "ent-1" out-ids))
       (should (member "hub-1" back-ids))
       (should (member "ext-1" back-ids))))
   ;; Focus on memory node works even when include-memory is nil.
   (let ((focus (org-wiki--index :focus-id "mem-1")))
     (should (equal (plist-get (plist-get focus :node) :id) "mem-1")))
   ;; Unknown ID raises structured org-wiki-error.
   (should-error (org-wiki--index :focus-id "missing-id") :type 'org-wiki-error)))

(ert-deftest org-wiki-index-test-mcp-tool ()
  (org-wiki-index-test--with-wiki
   (org-wiki-index-test--populate-sample)
   (let* ((raw (org-wiki-mcp--index-tool "full" "Concept" "" "true" "false" "2" "0"))
          (data (json-parse-string raw :object-type 'alist :array-type 'list))
          (entries (alist-get 'entries data)))
     (should (equal (alist-get 'mode data) "full"))
     (should (= 2 (length entries)))
     (should-not (assq 'summary (car entries))))
   ;; Invalid focus_id surfaces structured MCP tool error.
   (should-error (org-wiki-mcp--index-tool "" "" "nope" "" "" "" "")
                 :type 'mcp-server-lib-tool-error)
   ;; Tool registration includes wiki_index.
   (should (assoc "wiki_index" org-wiki-mcp--tools))
   (should (= 6 (length org-wiki-mcp--tools)))))

(ert-deftest org-wiki-index-test-disk-publish-and-zero-pollution ()
  (org-wiki-index-test--with-wiki
   (org-wiki-index-test--populate-sample)
   (let ((health-before (org-wiki--health))
         (file (expand-file-name "wiki-index.org" org-wiki-root)))
     ;; First write creates the file.
     (should (eq 'written (org-wiki-index-refresh)))
     (should (file-regular-p file))
     (should-not org-wiki-index-last-error)
     ;; Second write with no changes is a no-op.
     (should (eq 'unchanged (org-wiki-index-refresh)))
     (let ((content (with-temp-buffer (insert-file-contents file) (buffer-string))))
       (should-not (string-match-p ":WIKI_KIND:" content))
       (should-not (string-match-p ":ID:" content))
       (should (string-match-p "Core ［Map］" content))
       (should (string-match-p "\\[\\[id:hub-1\\]" content)))
     ;; Search never hits wiki-index.org.
     (let ((hits (org-wiki--search "Keyword & Alias Register" 20)))
       (should-not (seq-find (lambda (h) (equal (plist-get h :file) file)) hits)))
     ;; Health diagnostics remain identical (no swallowed orphans or source_ids_mismatch).
     (let ((health-after (org-wiki--health)))
       (should (equal (plist-get health-before :node-count)
                      (plist-get health-after :node-count)))
       (should (equal (plist-get health-before :issue-count)
                      (plist-get health-after :issue-count))))
     ;; Preserve handwritten preamble outside managed region.
     (let ((content (with-temp-buffer (insert-file-contents file) (buffer-string))))
       (with-temp-file file
         (insert "#+title: My Custom Index\nHandwritten note.\n\n"
                 (substring content (string-match "^# BEGIN org-wiki-index " content))))
       (when-let* ((buf (find-buffer-visiting file)))
         (with-current-buffer buf (revert-buffer t t t))))
     (org-wiki-index-test--write
      "extra.org"
      "* Extra\n:PROPERTIES:\n:ID: ext-n\n:WIKI_KIND: Concept\n:END:\n\n** Summary\nExtra.\n"
      "ext-n")
     (should (eq 'written (org-wiki-index-refresh)))
     (let ((updated (with-temp-buffer (insert-file-contents file) (buffer-string))))
       (should (string-match-p "Handwritten note\\." updated))
       (should (string-match-p "ext-n" updated)))
     ;; Tampering inside managed region refuses to overwrite.
     (let ((content (with-temp-buffer (insert-file-contents file) (buffer-string))))
       (with-temp-file file
         (insert (replace-regexp-in-string "Extra" "Tampered" content)))
       (when-let* ((buf (find-buffer-visiting file)))
         (with-current-buffer buf (revert-buffer t t t))))
     (should-error (org-wiki-index-refresh))
     (should org-wiki-index-last-error))
   ;; Refuse unmanaged existing file.
   (let ((org-wiki-index-file "plain.org"))
     (org-wiki-index-test--write "plain.org" "#+title: Plain\n")
     (should-error (org-wiki-index-refresh)))
   ;; Refuse symlink output.
   (let ((org-wiki-index-file "sym-index.org")
         (real (org-wiki-index-test--write "real.org" "x")))
     (make-symbolic-link real (expand-file-name "sym-index.org" org-wiki-root))
     (should-error (org-wiki-index-refresh)))
   ;; Refuse unsaved visiting buffer.
   (let* ((org-wiki-index-file "unsaved.org")
          (target (org-wiki-index-test--write "unsaved.org" "#+title: U\n")))
     (with-current-buffer (find-file-noselect target)
       (insert "dirty")
       (should-error (org-wiki-index-refresh))
       (set-buffer-modified-p nil)
       (kill-buffer)))))

(ert-deftest org-wiki-index-test-autosync-mode ()
  (org-wiki-index-test--with-wiki
   (org-wiki-index-test--populate-sample)
   (let ((file (expand-file-name "wiki-index.org" org-wiki-root)))
     (unwind-protect
         (progn
           (org-wiki-index-autosync-mode 1)
           ;; Saving a modified wiki file schedules and runs refresh.
           (let ((hub (expand-file-name "hub.org" org-wiki-root)))
             (with-current-buffer (find-file-noselect hub)
               (goto-char (point-max))
               (insert "\n")
               (save-buffer)))
           (let ((until (+ (float-time) 2)))
             (while (and (not (file-regular-p file)) (< (float-time) until))
               (accept-process-output nil 0.05)))
           (should (file-regular-p file))
           ;; Saving wiki-index.org itself must not schedule a refresh timer.
           (with-current-buffer (find-file-noselect file)
             (org-wiki-index--autosync-saved))
           (should-not (timerp org-wiki-index--autosync-timer))
           ;; Memory hook is ignored when include-memory is nil.
           (org-wiki-index--autosync-mutated "mem-1.org" 'remember)
           (should-not (timerp org-wiki-index--autosync-timer))
           ;; Memory hook schedules refresh when include-memory is t.
           (let ((org-wiki-index-include-memory t))
             (org-wiki-index--autosync-mutated "mem-1.org" 'remember)
             (should (timerp org-wiki-index--autosync-timer))))
       (org-wiki-index-autosync-mode -1)))))

(provide 'org-wiki-index-test)
;;; org-wiki-index-test.el ends here
