;;; ollama-buddy-accept.el --- Acceptance checks for the ollama-buddy setup -*- lexical-binding: t; -*-
;;; Commentary:
;; Answers: after `doom sync' and a daemon restart, does the live Emacs see the
;; ollama-buddy package, the C-c o / C-c O bindings, the 127.0.0.1:11435 server
;; and its models, and the @search plumbing?
;;
;; Preconditions (shell):
;;   ~/.config/emacs/bin/doom sync        # from a terminal outside Emacs
;;   systemctl --user restart emacs
;;   curl -s http://127.0.0.1:11435/api/tags   # must list a model
;;
;; Run against the daemon:
;;   emacsclient --eval '(progn (load-file "~/.config/doom/local/tests/ollama-buddy-accept.el") (ollama-buddy-accept-run))'
;;
;; Exit status 0 = no FAIL lines; non-zero = at least one FAIL.  Web search is
;; checked against the local SearXNG adapter (127.0.0.1:8888), not ollama.com.
;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defvar ollama-buddy-accept--results nil)

(defun ollama-buddy-accept--record (status name detail)
  (push (list status name detail) ollama-buddy-accept--results))

(defmacro ollama-buddy-accept--check (name &rest body)
  "Run BODY; record PASS with its value if non-nil, FAIL on nil or error."
  `(condition-case err
       (let ((val (progn ,@body)))
         (if val
             (ollama-buddy-accept--record "PASS" ,name (format "%S" val))
           (ollama-buddy-accept--record "FAIL" ,name "returned nil")))
     (error
      (ollama-buddy-accept--record "FAIL" ,name (error-message-string err)))))

(defun ollama-buddy-accept-run ()
  "Run all checks against the live daemon and return the report string.
Signals an error (non-zero emacsclient exit) when any check fails."
  (interactive)
  (setq ollama-buddy-accept--results nil)

  ;; 1. Package present on the build load-path (not just the repo clone).
  (ollama-buddy-accept--check "package on load-path"
    (let ((path (locate-library "ollama-buddy")))
      (and path (format "%s" path))))

  ;; 2. Autoloads exist before the package is loaded.
  (ollama-buddy-accept--check "menu commands fboundp (autoload)"
    (and (fboundp 'ollama-buddy-role-transient-menu)
         (fboundp 'ollama-buddy-transient-menu)))

  ;; 3. Key bindings from config.org's Ollama Buddy section.
  (ollama-buddy-accept--check "C-c o -> role menu"
    (eq (key-binding (kbd "C-c o")) 'ollama-buddy-role-transient-menu))
  (ollama-buddy-accept--check "C-c O -> main transient menu"
    (eq (key-binding (kbd "C-c O")) 'ollama-buddy-transient-menu))

  ;; 4. Loading the package pulls web-search in (required by ollama-buddy.el).
  (ollama-buddy-accept--check "package + web-search loaded"
    (progn
      (require 'ollama-buddy)
      (and (featurep 'ollama-buddy)
           (featurep 'ollama-buddy-web-search))))

  ;; 5. Server address configured for the user's server on 11435.
  (ollama-buddy-accept--check "host/port = 127.0.0.1:11435"
    (and (boundp 'ollama-buddy-host)
         (equal ollama-buddy-host "127.0.0.1")
         (eql ollama-buddy-port 11435)
         (format "%s:%s" ollama-buddy-host ollama-buddy-port)))

  ;; 6. Server reachable via the package's own connection check.
  (ollama-buddy-accept--check "ollama server reachable"
    (ollama-buddy--ollama-running))

  ;; 7. Model list from /api/tags is non-empty; print it.
  (let ((models (condition-case nil
                    (ollama-buddy--get-models)
                  (error nil))))
    (if (and (consp models) (cl-every #'stringp models))
        (ollama-buddy-accept--record "PASS" "models from /api/tags"
                                     (format "%S" models))
      (ollama-buddy-accept--record "FAIL" "models from /api/tags"
                                   (format "%S" models)))

    ;; 8. default-model: nil or one of the server's models (never a stale name).
    (let ((dm (and (boundp 'ollama-buddy-default-model)
                   ollama-buddy-default-model)))
      (if (or (null dm) (member dm models))
          (ollama-buddy-accept--record "PASS" "default-model"
                                       (format "%S" dm))
        (ollama-buddy-accept--record "FAIL" "default-model"
                                     (format "%S not in %S" dm models)))))

  ;; 9. Web search routed to the local SearXNG instance (config.org adapter).
  (ollama-buddy-accept--check "web-search SearXNG url"
    (and (boundp 'brust-ollama-web-search-searxng-url)
         (equal brust-ollama-web-search-searxng-url "http://127.0.0.1:8888")
         brust-ollama-web-search-searxng-url))
  (ollama-buddy-accept--check "web-search advice installed"
    (and (fboundp 'brust-ollama-web-search-sync)
         (fboundp 'brust-ollama-web-search-async)
         (advice-member-p #'brust-ollama-web-search-sync
                          'ollama-buddy-web-search--fetch-sync)
         (advice-member-p #'brust-ollama-web-search-async
                          'ollama-buddy-web-search--fetch)))

  ;; 10. @search(query) inline parsing (pure function, no network).
  (ollama-buddy-accept--check "@search parsing"
    (and (fboundp 'ollama-buddy-web-search-extract-inline-queries)
         (equal (ollama-buddy-web-search-extract-inline-queries
                 "prefix @search(Fedora 45) suffix")
                '("Fedora 45"))
         (equal (ollama-buddy-web-search-remove-inline-delimiters
                 "prefix @search(Fedora 45) suffix")
                "prefix Fedora 45 suffix")))

  ;; 11. Live web-search call through the adapter: results PASS, else FAIL.
  (let* ((res (condition-case err
                  (ollama-buddy-web-search--fetch-sync "Fedora Linux 45")
                (error (cons nil (error-message-string err)))))
         (ok (car res))
         (detail (cdr res)))
    (if ok
        (ollama-buddy-accept--record "PASS" "@search live (SearXNG)"
                                     (format "%d results" (length detail)))
      (ollama-buddy-accept--record "FAIL" "@search live (SearXNG)"
                                   (format "%S" detail))))

  (let* ((rows (nreverse ollama-buddy-accept--results))
         (fails (cl-count "FAIL" rows :key #'car :test #'string=))
         (lines (cons (format "ollama-buddy acceptance: %d checks, %d FAIL"
                              (length rows) fails)
                      (mapcar (lambda (r)
                                (format "  %-4s %-32s %s"
                                        (nth 0 r) (nth 1 r) (nth 2 r)))
                              rows)))
         (report (string-join lines "\n")))
    (if (> fails 0)
        (error "%s" report)
      report)))

(provide 'ollama-buddy-accept)
;;; ollama-buddy-accept.el ends here
