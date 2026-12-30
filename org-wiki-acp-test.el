;;; org-wiki-acp-test.el --- Tests for ACP Q&A and chat -*- lexical-binding: t; -*-

;; Copyright (C) 2026 John Wiegley

;;; Commentary:

;; Exercise config resolution, retrieval budgeting, streaming ACP ask
;; responses, failure handling, and MCP server attachment for chat.

;;; Code:

(require 'ert)
(require 'org-wiki-acp)
(require 'org-wiki-memory)
(require 'agent-shell-mock-agent)

(defconst org-wiki-acp-test--peer
  (expand-file-name "tests/digest_acp.py" (file-name-directory load-file-name)))

(defmacro org-wiki-acp-test--with-wiki (&rest body)
  "Run BODY against a temporary wiki directory and isolated state."
  (declare (indent 0) (debug t))
  `(let* ((org-wiki-root (make-temp-file "org-wiki-acp-" t))
          (org-roam-directory org-wiki-root)
          (org-id-locations (make-hash-table :test #'equal))
          (org-id-locations-file (expand-file-name "ids" org-wiki-root))
          (org-wiki--id-last-refresh 0)
          (org-wiki-qmd-enabled nil)
          (org-wiki-search-backend 'text)
          (org-wiki-acp-last-error nil)
          (org-wiki-acp--active-runs nil)
          (ask-buf (get-buffer "*org-wiki-ask*")))
     (when (buffer-live-p ask-buf) (kill-buffer ask-buf))
     (with-temp-file (expand-file-name "parent.org" org-wiki-root)
       (insert "* Parent\n:PROPERTIES:\n:ID: parent\n:WIKI_KIND: Concept\n:END:\n"
               "Notes about ACP retrieval.\n"
               "** Summary\nParent summary text.\n"
               "** Details\nDetailed body about ACP retrieval.\n"))
     (unwind-protect (progn ,@body)
       (dolist (run (copy-sequence org-wiki-acp--active-runs))
         (when-let* ((cancel (plist-get run :cancel))) (funcall cancel)))
       (when-let* ((b (get-buffer "*org-wiki-ask*"))) (kill-buffer b))
       (dolist (buf (buffer-list))
         (when-let* ((file (buffer-file-name buf)))
           (when (file-in-directory-p file org-wiki-root)
             (with-current-buffer buf (set-buffer-modified-p nil))
             (kill-buffer buf))))
       (delete-directory org-wiki-root t))))

(ert-deftest org-wiki-acp-test-resolve-config ()
  (let ((sample '((:identifier . demo) (:mode-line-name . "Demo"))))
    (let ((org-wiki-acp-agent-config-function (lambda () sample)))
      (should (equal (org-wiki-acp--resolve-config) sample)))
    (let ((org-wiki-acp-agent-config-function nil)
          (agent-shell-preferred-agent-config '(auto . demo))
          (agent-shell-agent-configs (list (lambda () sample))))
      (should (equal (org-wiki-acp--resolve-config) sample)))
    (let ((org-wiki-acp-agent-config-function nil)
          (agent-shell-preferred-agent-config nil))
      (should-error (org-wiki-acp--resolve-config) :type 'user-error))))

(ert-deftest org-wiki-acp-test-retrieve-and-budget ()
  (org-wiki-acp-test--with-wiki
   (let ((org-wiki-acp-context-budget 1000))
     (let ((items (org-wiki-acp--retrieve "ACP retrieval")))
       (should (= 1 (length items)))
       (should (equal (plist-get (car items) :id) "parent"))
       (should (string-match-p "Detailed body" (plist-get (car items) :body)))
       (let ((prompt (org-wiki-acp--ask-prompt "What?" items)))
         (should (string-match-p "Question: What\\?" prompt))
         (should (string-match-p "parent" prompt)))))
   (let ((org-wiki-acp-context-budget 10))
     (let ((items (org-wiki-acp--retrieve "ACP retrieval")))
       (should (= 10 (length (plist-get (car items) :body))))))))

(ert-deftest org-wiki-acp-test-ask-stdio-streaming ()
  (let* ((python (or (executable-find "python3") (ert-skip "Python 3 unavailable")))
         (org-wiki-acp-agent-config-function #'agent-shell-mock-agent-make-agent-config)
         (agent-shell-mock-agent-acp-command (list python org-wiki-acp-test--peer "ask"))
         (org-wiki-acp-timeout 15))
    (org-wiki-acp-test--with-wiki
     (let* ((run (org-wiki-ask "ACP retrieval"))
            (shell (plist-get run :shell))
            (until (+ (float-time) 15)))
       (while (and (not (plist-get run :done)) (< (float-time) until))
         (accept-process-output nil 0.05))
       (should (plist-get run :done))
       (should-not org-wiki-acp-last-error)
       ;; Let the deferred kill timer release the temp shell buffer.
       (accept-process-output nil 0.1)
       (should-not (buffer-live-p shell))
       (with-current-buffer "*org-wiki-ask*"
         (should (string-match-p "\\* ACP retrieval" (buffer-string)))
         (should (string-match-p "\\[\\[id:parent\\]\\[Parent\\]\\]" (buffer-string))))))))

(ert-deftest org-wiki-acp-test-ask-error-paths ()
  (let ((python (or (executable-find "python3") (ert-skip "Python 3 unavailable")))
        (org-wiki-acp-agent-config-function #'agent-shell-mock-agent-make-agent-config))
    (org-wiki-acp-test--with-wiki
     (dolist (case '(("cancel" . "cancelled") ("permission" . "permission")
                     ("timeout" . "timed out") ("exit" . ".")))
       (let* ((agent-shell-mock-agent-acp-command (list python org-wiki-acp-test--peer (car case)))
              (org-wiki-acp-timeout (if (member (car case) '("timeout" "exit")) 1 10))
              (run (org-wiki-ask "ACP retrieval")))
         (let ((until (+ (float-time) 12)))
           (while (and (not (plist-get run :done)) (< (float-time) until))
             (accept-process-output nil 0.05)))
         (should (plist-get run :done))
         (should (string-match-p (cdr case) org-wiki-acp-last-error))
         (accept-process-output nil 0.1)
         (should-not (buffer-live-p (plist-get run :shell)))))
     ;; Killing the answer buffer mid-turn cancels cleanly.
     (let* ((agent-shell-mock-agent-acp-command (list python org-wiki-acp-test--peer "ask"))
            (org-wiki-acp-timeout 10)
            (run (org-wiki-ask "ACP retrieval")))
       (kill-buffer "*org-wiki-ask*")
       (let ((until (+ (float-time) 10)))
         (while (and (not (plist-get run :done)) (< (float-time) until))
           (accept-process-output nil 0.05)))
       (should (plist-get run :done))))))

(ert-deftest org-wiki-acp-test-ask-two-stage-routing ()
  (let* ((python (or (executable-find "python3") (ert-skip "Python 3 unavailable")))
         (org-wiki-acp-agent-config-function #'agent-shell-mock-agent-make-agent-config)
         (org-wiki-acp-index-routing t)
         (org-wiki-acp-timeout 15))
    (org-wiki-acp-test--with-wiki
     ;; Add a 1-hop neighbor to verify neighbor expansion after routing.
     (with-temp-file (expand-file-name "parent.org" org-wiki-root)
       (insert "* Parent\n:PROPERTIES:\n:ID: parent\n:WIKI_KIND: Concept\n:END:\n"
               "Notes about ACP retrieval and [[id:nbr][Neighbor]].\n"
               "** Summary\nParent summary text.\n"))
     (with-temp-file (expand-file-name "nbr.org" org-wiki-root)
       (insert "* Neighbor\n:PROPERTIES:\n:ID: nbr\n:WIKI_KIND: Entity\n:END:\n"
               "Connected neighbor detail.\n"
               "** Summary\nNeighbor summary.\n"))
     ;; Parse helper handles fences and drops hallucinated IDs.
     (should (equal '("parent")
                    (org-wiki-acp--parse-routed-ids
                     "```json\n{\"ids\": [\"parent\", \"bogus\"]}\n```")))
     (should (null (org-wiki-acp--parse-routed-ids "not json")))
     ;; Zero literal hits triggers Stage 1 routing + 1-hop expansion + Stage 2 answer.
     (let* ((agent-shell-mock-agent-acp-command (list python org-wiki-acp-test--peer "ask-route"))
            (run (org-wiki-ask "unmatched natural query"))
            (until (+ (float-time) 15)))
       (while (and (not (plist-get run :done)) (< (float-time) until))
         (accept-process-output nil 0.05))
       (should (plist-get run :done))
       (should-not org-wiki-acp-last-error)
       (with-current-buffer "*org-wiki-ask*"
         (should (string-match-p "Routed Answer" (buffer-string)))
         (should (string-match-p "parent" (buffer-string)))
         (should (string-match-p "nbr" (buffer-string)))
         (should-not (string-match-p "hallucinated-id" (buffer-string)))))
     ;; Bad JSON in Stage 1 falls back cleanly to Stage 2 with empty context.
     (let* ((agent-shell-mock-agent-acp-command
             (list python org-wiki-acp-test--peer "ask-route-bad-json"))
            (run (org-wiki-ask "another unmatched query"))
            (until (+ (float-time) 15)))
       (while (and (not (plist-get run :done)) (< (float-time) until))
         (accept-process-output nil 0.05))
       (should (plist-get run :done))
       (should-not org-wiki-acp-last-error)
       (with-current-buffer "*org-wiki-ask*"
         (should (string-match-p "Gap Answer" (buffer-string))))))))

(ert-deftest org-wiki-acp-test-chat-mcp-servers-and-stdio ()
  (let* ((python (or (executable-find "python3") (ert-skip "Python 3 unavailable")))
         (bridge (expand-file-name "emacs-mcp-stdio.sh"
                                   (file-name-directory (locate-library "mcp-server-lib"))))
         (org-wiki-acp-stdio-bridge bridge)
         (org-wiki-mcp-server-id "wiki-acp-test")
         (mem-id "mem-acp-test")
         (org-wiki-mcp--registered nil)
         (org-wiki-memory--bindings (make-hash-table :test #'eq))
         (mcp-server-lib--running t)
         (org-wiki-acp-agent-config-function #'agent-shell-mock-agent-make-agent-config)
         (agent-shell-mock-agent-acp-command (list python org-wiki-acp-test--peer "chat"))
         (agent-shell-mcp-servers '(((name . "org-wiki") (command . "/ignored"))
                                    ((name . "custom") (command . "/bin/true") (args . ("-n"))))))
    (org-wiki-acp-test--with-wiki
     (let ((default-directory org-wiki-root)
           (org-wiki-acp-memory-server-id mem-id)
           shell)
       (unwind-protect
           (progn
             (let ((merged (org-wiki-acp--chat-mcp-servers nil)))
               (should (equal (mapcar (lambda (s) (alist-get 'name s)) merged)
                              '("org-wiki" "org-wiki-memory" "custom")))
               (should (equal (alist-get 'command (car merged)) bridge))
               (should (member (concat "--server-id=" org-wiki-mcp-server-id)
                               (alist-get 'args (car merged))))
               (should (member (concat "--server-id=" mem-id)
                               (alist-get 'args (cadr merged)))))
             ;; Verify auto-detection from live memory bindings.
             (let ((org-wiki-acp-memory-server-id nil))
               (org-wiki-memory-enable mem-id org-wiki-root)
               (should (equal (org-wiki-acp--detect-memory-server-id) mem-id)))
             ;; Start real ACP chat and inspect mcpServers sent in session/new.
             (let ((org-wiki-acp-memory-server-id mem-id)
                   chunks done token)
               (setq shell (org-wiki-chat))
               (should (mcp-server-lib-server-registered-p org-wiki-mcp-server-id))
               (setq token
                     (agent-shell-subscribe-to
                      :shell-buffer shell
                      :on-event
                      (lambda (event)
                        (pcase (alist-get :event event)
                          ('agent-message-chunk
                           (when-let* ((text (alist-get :text-chunk (alist-get :data event))))
                             (push text chunks)))
                          ('turn-complete (setq done t))))))
               (let ((deadline (+ (float-time) 15)))
                 (while (and (not (agent-shell-initialized-p :shell-buffer shell))
                             (< (float-time) deadline))
                   (accept-process-output nil 0.05)))
               (should (agent-shell-initialized-p :shell-buffer shell))
               (with-current-buffer shell
                 (agent-shell-insert :text "ping" :submit t :no-focus t :shell-buffer shell))
               (let ((deadline (+ (float-time) 15)))
                 (while (and (not done) (< (float-time) deadline))
                   (accept-process-output nil 0.05)))
               (with-current-buffer shell
                 (agent-shell-unsubscribe :subscription token))
               (should done)
               (let* ((payload (json-parse-string (apply #'concat (nreverse chunks))
                                                  :object-type 'alist :array-type 'list))
                      (names (mapcar (lambda (s) (alist-get 'name s))
                                     (alist-get 'mcpServers payload))))
                 (should (member "org-wiki" names))
                 (should (member "org-wiki-memory" names))
                 (should (member "custom" names)))))
         (when (buffer-live-p shell)
           (with-current-buffer shell
             (let ((kill-buffer-query-functions nil))
               (kill-buffer shell))))
         (when (mcp-server-lib-server-registered-p org-wiki-mcp-server-id)
           (mcp-server-lib-unregister-server org-wiki-mcp-server-id))
         (when (mcp-server-lib-server-registered-p mem-id)
           (mcp-server-lib-unregister-server mem-id)))))))

(provide 'org-wiki-acp-test)
;;; org-wiki-acp-test.el ends here
