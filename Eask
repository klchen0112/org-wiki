;; -*- mode: eask; lexical-binding: t -*-

(package "org-wiki"
         "0.2.0"
         "Org-native LLM Wiki (read-only spike)")

(website-url "https://github.com/jwiegley/dot-emacs")
(keywords "org" "wiki" "llm" "mcp")

(package-file "org-wiki.el")

(files "org-wiki.el" "org-wiki-health.el" "org-wiki-mcp.el"
       "org-wiki-commands.el" "org-wiki-gptel.el" "org-wiki-qmd.el" "org-wiki-memory.el" "org-wiki-digest.el")

(script "test" "eask test ert org-wiki-test.el org-wiki-commands-test.el org-wiki-gptel-test.el org-wiki-qmd-test.el org-wiki-memory-test.el org-wiki-digest-test.el")

(source "gnu")
(source "melpa")

(depends-on "emacs" "29.1")
(depends-on "org"   "9.6")
(depends-on "org-roam" "2.2")
(depends-on "org-ql" "0.7")
(depends-on "mcp-server-lib" "0.5")
(depends-on "agent-shell" "0.99.14")

(development
 (depends-on "ert")
 (depends-on "package-lint")
 (depends-on "relint")
 (depends-on "undercover")
 ;; Optional integration (org-wiki-gptel.el is a soft dependency on
 ;; gptel); development-only so the gptel tests run instead of skip.
 (depends-on "gptel"))
