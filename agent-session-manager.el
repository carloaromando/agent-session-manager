;;; agent-session-manager.el --- Manage agent-shell sessions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Carlo Aromando
;; SPDX-License-Identifier: BSD-3-Clause
;; Author: Carlo Aromando
;; Package-Requires: ((emacs "29.1") (agent-shell "0.60.0") (transient "0.4.0"))

;;; Commentary:
;;
;; An ibuffer-style list of agent-shell sessions, grouped by project.
;;
;; Open sessions come from `agent-shell-buffers'.  Closed ones come from a
;; per-agent backend; today only pi is registered, reading the session map
;; that the pi-acp adapter keeps.  The two lists are merged on the ACP
;; session id, and the open side always wins.
;;
;; RET opens an open session or resumes a closed one, `r' renames, `d'/`x'
;; delete, `k' kills a buffer without touching disk, `g' refreshes.
;;
;; Names you give sessions live in `agent-session-manager-names-file'.
;; Nothing is ever written into the agent's own data.

;;; Code:

(require 'agent-shell)
(require 'cl-lib)
(require 'iso8601)
(require 'map)
(require 'seq)
(require 'subr-x)
(require 'tabulated-list)
(require 'transient)

(declare-function projectile-project-root "projectile")
(declare-function shell-maker-set-buffer-name "shell-maker")

(defgroup agent-session-manager nil
  "Manage agent-shell sessions."
  :group 'tools)


;;;; Customization

(defcustom agent-session-manager-names-file
  (locate-user-emacs-file "agent-session-manager.eld")
  "File holding the names given to sessions, keyed by ACP session id."
  :type 'file
  :group 'agent-session-manager)

(defcustom agent-session-manager-archive-file
  (locate-user-emacs-file "agent-session-manager-archive.eld")
  "File holding the ids of archived sessions.
Kept apart from the names file so neither has to know about the other."
  :type 'file
  :group 'agent-session-manager)

(defcustom agent-session-manager-pi-map-file
  (expand-file-name "~/.pi/pi-acp/session-map.json")
  "Session map written by the pi-acp adapter."
  :type 'file
  :group 'agent-session-manager)

(defcustom agent-session-manager-free-group-name "Free"
  "Heading for sessions that belong to no project."
  :type 'string
  :group 'agent-session-manager)

(defcustom agent-session-manager-name-max-width 48
  "Width at which a derived session name is truncated.
Keep it below the Name column so long names do not push the columns that
follow out of line."
  :type 'integer
  :group 'agent-session-manager)

(defconst agent-session-manager--scan-max-bytes 262144
  "How much of a session file to read when deriving its name.")

(defconst agent-session-manager--scan-max-lines 500
  "How many lines of a session file to scan when deriving its name.")


;;;; Faces

(defface agent-session-manager-group
  '((t :inherit font-lock-function-name-face :weight bold))
  "Face for project headings.")

(defface agent-session-manager-status
  '((((background light)) :background "grey88")
    (((background dark)) :background "grey25"))
  "Quiet badge behind every status, whatever the status says.")

(defface agent-session-manager-ready
  '((t :inherit (success agent-session-manager-status)))
  "Face for sessions waiting for your next prompt.")

(defface agent-session-manager-busy
  '((t :inherit (warning agent-session-manager-status)))
  "Face for sessions the agent is working on.")

(defface agent-session-manager-blocked
  '((t :inherit (error agent-session-manager-status)))
  "Face for sessions waiting on a permission answer.")

(defface agent-session-manager-starting
  '((t :inherit (shadow agent-session-manager-status) :slant italic))
  "Face for shells that have no session id yet.")

(defface agent-session-manager-temp
  '((t :inherit (font-lock-keyword-face agent-session-manager-status)))
  "Face for a throwaway session, which dies with its buffer.")

(defface agent-session-manager-closed
  '((t :inherit (shadow agent-session-manager-status)))
  "Face for sessions with no live buffer.")

(defface agent-session-manager-missing
  '((t :inherit (shadow agent-session-manager-status) :strike-through t))
  "Face for the status of a session whose file is gone.")

(defface agent-session-manager-flagged
  '((t :inherit dired-flagged))
  "Face for the name of a row marked for deletion, as dired flags its own.")

(defface agent-session-manager-missing-name
  '((t :inherit shadow :strike-through t))
  "Face for the name of a session whose file is gone.
Carries no badge: that belongs to the status cell alone.")


;;;; Backends
;;
;; A backend knows how to reach one agent's closed sessions.  It is a plist
;; with four functions:
;;
;;   :sessions     no arguments, returns a list of session alists carrying
;;                 :id, :cwd, :file, :created and :updated
;;   :resume       called with a session, resumes it
;;   :delete       called with a session, removes it from disk
;;   :default-name called with a session, returns a name or nil

(defvar agent-session-manager-backends nil
  "Alist of agent identifier to backend plist.")

(defun agent-session-manager--backend (agent)
  "Return the backend registered for AGENT, or nil."
  (alist-get agent agent-session-manager-backends))


;;;; pi backend

(defun agent-session-manager--read-json (file)
  "Parse FILE as JSON, or return nil when it does not exist."
  (when (file-exists-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (condition-case err
          (json-parse-buffer :object-type 'alist
                             :array-type 'list
                             :null-object nil
                             :false-object nil)
        (error
         (error "Cannot read %s: %s" file (error-message-string err)))))))

(defun agent-session-manager--parse-time (string)
  "Return STRING parsed as an ISO 8601 time, or nil."
  (when (and string (not (string-empty-p string)))
    (encode-time (iso8601-parse string))))

(defun agent-session-manager--pi-sessions ()
  "Return the sessions pi-acp knows about."
  (let ((entries (alist-get 'sessions
                            (agent-session-manager--read-json
                             agent-session-manager-pi-map-file))))
    (mapcar
     (lambda (entry)
       (let* ((session (cdr entry))
              (file (alist-get 'sessionFile session)))
         (list (cons :id (alist-get 'sessionId session))
               (cons :agent 'pi)
               (cons :cwd (alist-get 'cwd session))
               (cons :file file)
               (cons :created (agent-session-manager--pi-created file))
               (cons :model (agent-session-manager--pi-model file))
               (cons :updated (agent-session-manager--parse-time
                               (alist-get 'updatedAt session))))))
     entries)))

(defvar agent-session-manager--pi-scan-cache (make-hash-table :test #'equal)
  "Scan results keyed by session file and its modification time.")

(defun agent-session-manager--pi-scan-1 (file)
  "Scan FILE for the facts we show: its creation time, opening prompt and model.

Only the first `agent-session-manager--scan-max-bytes' bytes are read,
and the scan stops as soon as all three facts are in hand, so a long
transcript costs the same as a short one.  The last line of the prefix is
dropped because a byte cut lands mid-line.  Returns an alist of :created,
:name and :model, any of which may be nil."
  (with-temp-buffer
    (insert-file-contents file nil 0 agent-session-manager--scan-max-bytes)
    (goto-char (point-max))
    (unless (bolp)
      (delete-region (line-beginning-position) (point-max)))
    (goto-char (point-min))
    (let ((created nil)
          (name nil)
          (model nil)
          (lines 0))
      (while (and (not (eobp))
                  (not (and created name model))
                  (< lines agent-session-manager--scan-max-lines))
        (let ((line (buffer-substring-no-properties
                     (line-beginning-position) (line-end-position))))
          (unless (string-empty-p line)
            ;; We are after three specific records.  A line we cannot read is
            ;; skipped rather than fatal: the worst case is a session shown
            ;; without its date, its derived name or its model.
            (when-let* ((record (ignore-error json-error
                                  (json-parse-string line
                                                     :object-type 'alist
                                                     :array-type 'list
                                                     :null-object nil
                                                     :false-object nil)))
                        (type (alist-get 'type record)))
              (cond
               ((and (null created) (equal type "session"))
                (setq created (agent-session-manager--parse-time
                               (alist-get 'timestamp record))))
               ((and (null model) (equal type "model_change"))
                (setq model (alist-get 'modelId record)))
               ((and (null name)
                     (equal type "message")
                     (equal (map-nested-elt record '(message role)) "user"))
                (setq name (agent-session-manager--trim-name
                            (seq-some (lambda (part)
                                        (and (equal (alist-get 'type part) "text")
                                             (alist-get 'text part)))
                                      (map-nested-elt record '(message content))))))
               ((and (null model)
                     (equal type "message")
                     (equal (map-nested-elt record '(message role)) "assistant"))
                (setq model (alist-get 'model (alist-get 'message record))))))))
        (setq lines (1+ lines))
        (forward-line 1))
      (list (cons :created created)
            (cons :name name)
            (cons :model model)))))

(defun agent-session-manager--pi-scan (file)
  "Return the cached scan of FILE, or nil when it cannot be read."
  (when (and file (file-readable-p file))
    (let ((key (cons file (file-attribute-modification-time
                           (file-attributes file)))))
      (or (gethash key agent-session-manager--pi-scan-cache)
          (puthash key (agent-session-manager--pi-scan-1 file)
                   agent-session-manager--pi-scan-cache)))))

(defun agent-session-manager--pi-created (file)
  "Return the time FILE's session was created, or nil."
  (alist-get :created (agent-session-manager--pi-scan file)))

(defun agent-session-manager--pi-model (file)
  "Return the model FILE's session was opened with, or nil."
  (alist-get :model (agent-session-manager--pi-scan file)))

(defun agent-session-manager--pi-default-name (session)
  "Return the first thing the user said in SESSION, or nil."
  (alist-get :name (agent-session-manager--pi-scan
                    (alist-get :file session))))

(defun agent-session-manager--pi-resume (session)
  "Resume SESSION."
  (agent-shell-resume-session (alist-get :id session)))

(defun agent-session-manager--pi-delete (session)
  "Delete SESSION: its file to trash, then its entry in the map."
  (when-let* ((file (alist-get :file session)))
    (when (file-exists-p file)
      ;; Bound here so the session goes to the trash whatever the user's
      ;; global setting is: losing a transcript should take two steps.
      (let ((delete-by-moving-to-trash t))
        (delete-file file t))))
  (let* ((map-file agent-session-manager-pi-map-file)
         (json (agent-session-manager--read-json map-file))
         (id (alist-get :id session)))
    (when json
      (setf (alist-get 'sessions json)
            (seq-remove (lambda (entry)
                          (equal (alist-get 'sessionId (cdr entry)) id))
                        (alist-get 'sessions json)))
      (with-temp-file map-file
        (insert (json-serialize json :null-object nil :false-object nil))))))

(setf (alist-get 'pi agent-session-manager-backends)
      (list :sessions #'agent-session-manager--pi-sessions
            :resume #'agent-session-manager--pi-resume
            :delete #'agent-session-manager--pi-delete
            :default-name #'agent-session-manager--pi-default-name))


;;;; Names you give sessions

(defvar agent-session-manager--pending-names (make-hash-table :test #'eq)
  "Names given to sessions that had no id yet, keyed by buffer.")

(defun agent-session-manager--read-names ()
  "Return the saved names as an alist of id to name."
  (let ((file agent-session-manager-names-file))
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (condition-case err
            (read (current-buffer))
          (error
           (error "Cannot read %s: %s" file (error-message-string err))))))))

(defun agent-session-manager--write-names (names)
  "Write NAMES to `agent-session-manager-names-file'."
  (let ((file agent-session-manager-names-file))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (insert ";; Session names for agent-session-manager.  Edited by Emacs.\n")
      (prin1 names (current-buffer))
      (insert "\n"))))

(defun agent-session-manager--saved-name (id)
  "Return the name saved for ID, or nil."
  (when id
    (alist-get id (agent-session-manager--read-names) nil nil #'equal)))

(defun agent-session-manager--save-name (id name)
  "Save NAME for ID, or drop the entry when NAME is nil."
  (let ((names (agent-session-manager--read-names)))
    (setf (alist-get id names nil t #'equal) name)
    (agent-session-manager--write-names names)))



;;;; The archive, the view, the marks

(defvar-local agent-session-manager--view 'recent
  "Which half of the world this buffer shows: `recent' or `archived'.")

(defvar-local agent-session-manager--marked nil
  "Ids marked for deletion in this buffer.
Kept by id rather than as text, so a refresh does not quietly drop them.")

(defvar agent-session-manager--ephemeral (make-hash-table :test #'eq)
  "Shell buffers whose session is deleted when they are killed.")

(defun agent-session-manager--read-archive ()
  "Return the ids of archived sessions."
  (let ((file agent-session-manager-archive-file))
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (condition-case err
            (read (current-buffer))
          (error
           (error "Cannot read %s: %s" file (error-message-string err))))))))

(defun agent-session-manager--write-archive (ids)
  "Write IDS to `agent-session-manager-archive-file'."
  (let ((file agent-session-manager-archive-file))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (insert ";; Archived sessions for agent-session-manager.  Edited by Emacs.\n")
      (prin1 ids (current-buffer))
      (insert "\n"))))

(defun agent-session-manager--archive-id (id archive)
  "Add ID to the archive when ARCHIVE is non-nil, drop it otherwise."
  (let ((ids (agent-session-manager--read-archive)))
    (agent-session-manager--write-archive
     (if archive
         (cons id (delete id ids))
       (delete id ids)))))

;;;; Reading sessions

(defun agent-session-manager--trim-name (text)
  "Return TEXT's first line, trimmed to a readable width."
  (let ((line (string-trim (car (split-string (or text "") "\n")))))
    (cond
     ((string-empty-p line) nil)
     ((> (length line) agent-session-manager-name-max-width)
      (concat (substring line 0 (- agent-session-manager-name-max-width 3))
              "..."))
     (t line))))

(defun agent-session-manager--shell-title (buffer)
  "Return the session title agent-shell tracks for BUFFER, or nil.
This is the one place we read agent-shell's internal state: there is no
public accessor for the title.  It breaks loudly if upstream changes."
  (agent-session-manager--trim-name
   (map-nested-elt (buffer-local-value 'agent-shell--state buffer)
                   '(:session :title))))

(defun agent-session-manager--shell-model (buffer)
  "Return the model agent-shell reports for BUFFER, or nil."
  (when-let* ((state (buffer-local-value 'agent-shell--state buffer)))
    (agent-shell-get-model-name state)))

(defun agent-session-manager--project-root (directory)
  "Return the project root holding DIRECTORY, or nil when there is none."
  (when (and directory (file-directory-p directory))
    (let ((default-directory (file-name-as-directory directory)))
      (cond
       ((and (bound-and-true-p projectile-mode)
             (fboundp 'projectile-project-root))
        (projectile-project-root))
       (t
        (when-let* ((project (project-current nil default-directory)))
          (project-root project)))))))

(defun agent-session-manager--open-sessions ()
  "Return a session alist for every live agent-shell buffer."
  (mapcar
   (lambda (buffer)
     (let ((id (agent-shell-session-id :shell-buffer buffer))
           (cwd (buffer-local-value 'default-directory buffer))
           (model (agent-session-manager--shell-model buffer)))
       (append
        (list (cons :id id)
              (cons :buffer buffer)
              (cons :agent (map-elt (agent-shell-get-config buffer) :identifier))
              (cons :cwd cwd)
              (cons :status (if id
                                (agent-shell-status :shell-buffer buffer)
                              'starting))
              (cons :title (agent-session-manager--shell-title buffer)))
        (when model (list (cons :model model))))))
   (agent-shell-buffers)))

(defun agent-session-manager--closed-sessions ()
  "Return the sessions every backend knows about."
  (seq-mapcat
   (lambda (entry)
     (funcall (plist-get (cdr entry) :sessions)))
   agent-session-manager-backends))

(defun agent-session-manager--merge (open closed)
  "Merge OPEN and CLOSED sessions on their id.

An open session keeps its buffer, status, title and live model, and takes
the dates, file path and stored model from the stored side when they are
there.  A live session is on disk too from the moment the agent opens it,
so its dates show while you work, not only once it is closed."
  (let ((stored (make-hash-table :test #'equal))
        (open-ids nil))
    (dolist (session closed)
      (puthash (alist-get :id session) session stored))
    (dolist (session open)
      (when-let* ((id (alist-get :id session)))
        (push id open-ids)))
    (append
     (mapcar
      (lambda (session)
        (if-let* ((id (alist-get :id session))
                  (disk (gethash id stored)))
            ;; Appended, so the keys the open side already carries win.
            (append session
                    (list (cons :file (alist-get :file disk))
                          (cons :created (alist-get :created disk))
                          (cons :updated (alist-get :updated disk))
                          (cons :model (alist-get :model disk))))
          session))
      open)
     (seq-remove (lambda (session)
                   (member (alist-get :id session) open-ids))
                 closed))))

(defun agent-session-manager--status (session)
  "Return the status to show for SESSION."
  (or (when (gethash (alist-get :buffer session)
                     agent-session-manager--ephemeral)
        'temp)
      (alist-get :status session)
      (if (and (alist-get :file session)
               (not (file-exists-p (alist-get :file session))))
          'missing
        'closed)))

(defun agent-session-manager--default-name (session)
  "Return the name SESSION's backend derives for it, or nil."
  (when-let* ((backend (agent-session-manager--backend
                        (alist-get :agent session)))
              (derive (plist-get backend :default-name)))
    (funcall derive session)))

(defun agent-session-manager--sessions ()
  "Return the sessions this buffer shows, decorated and grouped.

Which half you get depends on `agent-session-manager--view': archived
sessions stay out of the recent list and are the only thing the archived
view shows."
  (let* ((sessions (agent-session-manager--merge
                    (agent-session-manager--open-sessions)
                    (agent-session-manager--closed-sessions)))
         (archived (agent-session-manager--read-archive))
         (wanted (eq agent-session-manager--view 'archived))
         (counters (make-hash-table :test #'equal)))
    (mapcar
     (lambda (session)
       (let* ((id (alist-get :id session))
              (root (agent-session-manager--project-root
                     (alist-get :cwd session)))
              (group (if root
                         (file-name-nondirectory (directory-file-name root))
                       agent-session-manager-free-group-name))
              (name (or (agent-session-manager--saved-name id)
                        (alist-get :title session)
                        (agent-session-manager--default-name session)
                        (when (gethash (alist-get :buffer session)
                                       agent-session-manager--ephemeral)
                          "Temporary session")
                        (let ((n (1+ (gethash group counters 0))))
                          (puthash group n counters)
                          (format "New Session %d" n)))))
         (append (list (cons :root root)
                       (cons :group group)
                       (cons :name name)
                       (cons :status (agent-session-manager--status session)))
                 session)))
     (seq-filter (lambda (session)
                   (eq (and (member (alist-get :id session) archived) t) wanted))
                 sessions))))


;;;; Printing

(defun agent-session-manager--group-p (id)
  "Return non-nil when tabulated list ID is a project heading."
  (and (consp id) (eq (car id) 'group)))

(defun agent-session-manager--status-face (status)
  "Return the face for STATUS."
  (pcase status
    ('ready 'agent-session-manager-ready)
    ('busy 'agent-session-manager-busy)
    ('blocked 'agent-session-manager-blocked)
    ('starting 'agent-session-manager-starting)
    ('temp 'agent-session-manager-temp)
    ('closed 'agent-session-manager-closed)
    ('missing 'agent-session-manager-missing)))

(defun agent-session-manager--format-time (time)
  "Return TIME as a short stamp, or a dash when it is nil."
  (if time (format-time-string "%Y-%m-%d %H:%M" time) "-"))

(defun agent-session-manager--columns (session)
  "Return the printed columns of SESSION."
  (let* ((status (alist-get :status session))
         (name (alist-get :name session)))
    (vector
     (propertize (symbol-name status)
                 'face (agent-session-manager--status-face status))
     (cond
      ;; Marked wins over missing: a row about to go should say so first.
      ((member (alist-get :id session) agent-session-manager--marked)
       (propertize name 'face 'agent-session-manager-flagged))
      ((eq status 'missing)
       (propertize name 'face 'agent-session-manager-missing-name))
      (t name))
     (format "%s" (or (alist-get :agent session) "-"))
     (format "%s" (or (alist-get :model session) "-"))
     (agent-session-manager--format-time (alist-get :created session))
     (agent-session-manager--format-time (alist-get :updated session)))))

(defun agent-session-manager--sort-key (session)
  "Return the string SESSION sorts on inside its group."
  (downcase (alist-get :name session)))

(defvar-local agent-session-manager--collapsed nil
  "Names of the project headings folded shut in this buffer.")

(defun agent-session-manager--collapsed-p (group)
  "Return non-nil when GROUP is folded shut."
  (member group agent-session-manager--collapsed))

(defun agent-session-manager--entries ()
  "Return tabulated list entries, project headings included."
  (let* ((sessions (agent-session-manager--sessions))
         (groups (seq-uniq (mapcar (lambda (s) (alist-get :group s)) sessions)))
         (free agent-session-manager-free-group-name)
         (ordered (append
                   (sort (seq-remove (lambda (g) (equal g free)) groups)
                         #'string-lessp)
                   (seq-filter (lambda (g) (equal g free)) groups)))
         (entries nil))
    (dolist (group ordered)
      (let ((collapsed (agent-session-manager--collapsed-p group)))
        (push (list (cons 'group group)
                    (vector (concat (if collapsed "\u25b6" "\u25bc") " " group)
                            "" "" "" ""))
              entries)
        (unless collapsed
          (dolist (session (sort (seq-filter
                                  (lambda (s) (equal (alist-get :group s) group))
                                  sessions)
                                 (lambda (a b)
                                   (string-lessp
                                    (agent-session-manager--sort-key a)
                                    (agent-session-manager--sort-key b)))))
            (push (list session (agent-session-manager--columns session))
                  entries)))))
    (nreverse entries)))

(defun agent-session-manager--print-entry (id columns)
  "Print entry ID with COLUMNS, drawing project headings our own way.

A heading sits at column zero, left of its sessions, which keep the two
columns `tabulated-list-padding' reserves for their delete mark.  Every
heading but the first gets a blank line above it."
  (if (agent-session-manager--group-p id)
      (let ((start (point)))
        (unless (= (point) (point-min))
          (insert "\n"))
        (insert (propertize (aref columns 0)
                            'face 'agent-session-manager-group))
        (insert "\n")
        (put-text-property start (point) 'tabulated-list-id id))
    (tabulated-list-print-entry id columns)))


;;;; Commands

(defun agent-session-manager--session-at-point ()
  "Return the session on this line, or signal when there is none."
  (let ((id (tabulated-list-get-id)))
    (when (or (null id) (agent-session-manager--group-p id))
      (user-error "Not on a session"))
    id))

(defun agent-session-manager--agent-config (identifier)
  "Return the known agent configuration whose identifier is IDENTIFIER."
  (let ((entries (if (functionp agent-shell-agent-configs)
                     (funcall agent-shell-agent-configs)
                   agent-shell-agent-configs)))
    (seq-find (lambda (config)
                (eq (map-elt config :identifier) identifier))
              (mapcar (lambda (entry)
                        (if (functionp entry) (funcall entry) entry))
                      entries))))

(defun agent-session-manager--apply-marks ()
  "Put the delete marker beside every marked row.
The red on the name is decided in `agent-session-manager--columns', so the
rest of the row keeps its own colours."
  ;; The list is read-only, and we write into it outside the print machinery
  ;; that lifts that for itself.
  (let ((inhibit-read-only t))
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (let ((id (tabulated-list-get-id)))
          (when (and id
                     (not (agent-session-manager--group-p id))
                     (member (alist-get :id id) agent-session-manager--marked))
            (tabulated-list-put-tag "D")))
        (forward-line 1)))))

(defun agent-session-manager--redraw ()
  "Re-colour and re-print the rows already read, then mark them.
Cheaper than a refresh, which goes back to disk; the session data is
unchanged, only the marks that decide how a name is painted."
  (setq tabulated-list-entries
        (mapcar (lambda (entry)
                  (let ((id (car entry)))
                    (if (agent-session-manager--group-p id)
                        entry
                      (list id (agent-session-manager--columns id)))))
                tabulated-list-entries))
  (tabulated-list-print t t)
  (agent-session-manager--apply-marks))

(defun agent-session-manager-refresh ()
  "Rebuild the list from agent-shell and from disk."
  (interactive)
  (setq-local mode-name (if (eq agent-session-manager--view 'archived)
                            "Agent Sessions (archive)"
                          "Agent Sessions"))
  (setq tabulated-list-entries (agent-session-manager--entries))
  (agent-session-manager--redraw))

(defun agent-session-manager-toggle-group ()
  "Fold or unfold the project heading on this line."
  (interactive)
  (let ((id (tabulated-list-get-id)))
    (unless (agent-session-manager--group-p id)
      (user-error "Not on a project"))
    (let ((group (cdr id)))
      (if (agent-session-manager--collapsed-p group)
          (setq agent-session-manager--collapsed
                (delete group agent-session-manager--collapsed))
        (push group agent-session-manager--collapsed)))
    (agent-session-manager-refresh)))

(defun agent-session-manager--resume (session &optional ask)
  "Resume SESSION, asking which agent to use when ASK is non-nil.

Without ASK the session reopens under the agent that produced it, which
is the agent whose backend listed it.  `agent-shell-resume-session' would
otherwise put up a picker, so we hand it the configuration ourselves."
  (let* ((root (alist-get :root session))
         (cwd (alist-get :cwd session))
         (directory (or root cwd))
         (agent (alist-get :agent session))
         (config (unless ask (agent-session-manager--agent-config agent))))
    (unless (and directory (file-directory-p directory))
      (user-error "Directory is gone: %s" (or directory "unknown")))
    (when (and (not ask) (not config))
      (user-error "No agent configuration for %s; use M-RET to pick one" agent))
    (let ((default-directory (file-name-as-directory directory)))
      ;; The only lever agent-shell gives us over its picker.  It breaks
      ;; loudly if upstream renames it.
      (cl-letf (((symbol-function 'agent-shell--auto-preferred-config)
                 (lambda (&rest _) config)))
        (agent-shell-resume-session (alist-get :id session))))))

(defun agent-session-manager-visit ()
  "Act on this line: fold a project, open a session, resume a closed one."
  (interactive)
  (if (agent-session-manager--group-p (tabulated-list-get-id))
      (agent-session-manager-toggle-group)
    (let* ((session (agent-session-manager--session-at-point))
           (buffer (alist-get :buffer session))
           (status (alist-get :status session)))
      (cond
       ((buffer-live-p buffer)
        (pop-to-buffer buffer))
       ((eq status 'missing)
        (user-error "Session file is gone (%s); remove the entry with d then x"
                    (alist-get :file session)))
       ((eq status 'starting)
        (user-error "Session has no id yet"))
       (t
        (agent-session-manager--resume session))))))

(defun agent-session-manager-visit-with-agent ()
  "Resume the session on this line, picking the agent yourself."
  (interactive)
  (let ((session (agent-session-manager--session-at-point)))
    (when (buffer-live-p (alist-get :buffer session))
      (user-error "Session is already open"))
    (when (memq (alist-get :status session) '(missing starting))
      (user-error "Nothing to resume"))
    (agent-session-manager--resume session t)))

(defun agent-session-manager--default-directory-at-point ()
  "Return a sensible directory to start the file prompt from."
  (let ((id (tabulated-list-get-id)))
    (if (and id (not (agent-session-manager--group-p id)))
        (or (alist-get :root id) (alist-get :cwd id) default-directory)
      default-directory)))

(defun agent-session-manager--register-ephemeral (shell)
  "Make SHELL throwaway: killing its buffer deletes the session too."
  (when (buffer-live-p shell)
    (puthash shell t agent-session-manager--ephemeral)
    (with-current-buffer shell
      (add-hook 'kill-buffer-hook
                #'agent-session-manager--delete-ephemeral nil t))))

(defun agent-session-manager--delete-ephemeral ()
  "Delete the session of the throwaway shell being killed.

Runs from `kill-buffer-hook', so the shell is still alive and can still
say which session it holds.  An Emacs that dies without killing the buffer
never reaches this, and the session stays behind for `d' and `x'."
  (when (gethash (current-buffer) agent-session-manager--ephemeral)
    (remhash (current-buffer) agent-session-manager--ephemeral)
    (when-let* ((id (agent-shell-session-id))
                (agent (map-elt (agent-shell-get-config (current-buffer))
                                :identifier))
                (backend (agent-session-manager--backend agent))
                (session (seq-find (lambda (candidate)
                                     (equal (alist-get :id candidate) id))
                                   (funcall (plist-get backend :sessions)))))
      (funcall (plist-get backend :delete) session)
      (agent-session-manager--save-name id nil))))

(defun agent-session-manager--new-shell (thunk ephemeral)
  "Call THUNK to start a shell and return it, marking it EPHEMERAL.

`agent-shell-session-strategy' is pinned to `new' for the call: left at
its default the agent offers the sessions it already has for that
directory, which is a question you have already answered by pressing a
key that says new."
  (let ((before (agent-shell-buffers))
        (agent-shell-session-strategy 'new))
    (funcall thunk)
    (let ((shell (seq-find (lambda (buffer) (not (memq buffer before)))
                           (agent-shell-buffers))))
      (when (and shell ephemeral)
        (agent-session-manager--register-ephemeral shell))
      shell)))

(defun agent-session-manager--new (file ask ephemeral)
  "Start a session on FILE, asking which agent to use when ASK is non-nil.

The shell opens at FILE's project root when projectile knows one, so the
session lands in that project; a file outside any project opens in its own
directory and lands under `agent-session-manager-free-group-name'.
Either way FILE itself is handed to the agent as the opening context.

With EPHEMERAL the session is deleted when its buffer is killed.

Left alone, agent-shell picks the agent named by
`agent-shell-preferred-agent-config' and only puts up its picker when that
is unset.  ASK takes the preference out of the way so the picker always
appears."
  (let* ((file (expand-file-name file))
         (directory (if (file-directory-p file)
                        file
                      (file-name-directory file)))
         (root (agent-session-manager--project-root directory))
         (manager (current-buffer)))
    (unless (file-exists-p file)
      (user-error "No such file: %s" file))
    (let ((default-directory (file-name-as-directory (or root directory)))
          ;; The @FILE reference is the only context we want.
          (context (agent-shell--get-files-context :files (list file))))
      ;; `agent-shell' starts a new shell through its DWIM path, which
      ;; carries context from the current buffer: here that is the session
      ;; list, so its line at point would end up in the prompt.  Suppressing
      ;; `agent-shell-context-sources' is not enough: the viewport re-reads
      ;; context while it displays a deferred shell, outside that binding.
      ;; Hand `agent-shell' the @FILE reference instead, so that is all it
      ;; inserts, whatever the agent-shell version does later.
      (cl-letf (((symbol-function 'agent-shell--context)
                 (lambda (&rest _) context)))
        (agent-session-manager--new-shell
         (lambda ()
           (if ask
               ;; The only lever agent-shell gives us over its picker.  It
               ;; breaks loudly if upstream renames it.
               (cl-letf (((symbol-function 'agent-shell--auto-preferred-config)
                          (lambda (&rest _) nil)))
                 (agent-shell '(4)))
             (agent-shell '(4))))
         ephemeral)))
    (when (buffer-live-p manager)
      (with-current-buffer manager
        ;; A session born here belongs to the recent list, so show it.
        (agent-session-manager--set-view 'recent)))))

(defun agent-session-manager-new (file)
  "Start a session on FILE with your preferred agent."
  (interactive
   (list (read-file-name
          "New session on file: "
          (agent-session-manager--default-directory-at-point)
          nil t)))
  (agent-session-manager--new file nil nil))

(defun agent-session-manager-new-with-agent (file)
  "Start a session on FILE, picking the agent yourself."
  (interactive
   (list (read-file-name
          "New session on file (pick agent): "
          (agent-session-manager--default-directory-at-point)
          nil t)))
  (agent-session-manager--new file t nil))

(defun agent-session-manager-new-temp-on-file (file)
  "Start a throwaway session on FILE.

Same as `agent-session-manager-new', except that closing the shell deletes
the session: no transcript, no row left behind."
  (interactive
   (list (read-file-name
          "Throwaway session on file: "
          (agent-session-manager--default-directory-at-point)
          nil t)))
  (agent-session-manager--new file nil t))

(defun agent-session-manager-new-temp ()
  "Start a throwaway session in a scratch directory.

The directory is agent-shell's own temporary one, which it trashes when
the buffer dies; we delete the session that goes with it, so nothing is
left behind."
  (interactive)
  (let ((manager (current-buffer)))
    (agent-session-manager--new-shell #'agent-shell-new-temp-shell t)
    (when (buffer-live-p manager)
      (with-current-buffer manager
        (agent-session-manager--set-view 'recent)))))

(defun agent-session-manager-rename (name)
  "Give the session on this line the NAME you type."
  (interactive
   (list (read-string "Session name: "
                      (alist-get :name (agent-session-manager--session-at-point)))))
  (let* ((session (agent-session-manager--session-at-point))
         (id (alist-get :id session))
         (buffer (alist-get :buffer session))
         (name (string-trim name)))
    (when (string-empty-p name)
      (user-error "Name cannot be empty"))
    (when (buffer-live-p buffer)
      (shell-maker-set-buffer-name buffer name))
    (cond
     (id
      (agent-session-manager--save-name id name))
     ((buffer-live-p buffer)
      (puthash buffer name agent-session-manager--pending-names)
      (message "Named the buffer; saving to disk once the session gets an id. Close it first and the name is lost")))
    (agent-session-manager-refresh)))

(defun agent-session-manager--flush-pending-names ()
  "Save names given to sessions that have since received an id."
  (maphash
   (lambda (buffer name)
     (if (not (buffer-live-p buffer))
         (remhash buffer agent-session-manager--pending-names)
       (when-let* ((id (agent-shell-session-id :shell-buffer buffer)))
         (agent-session-manager--save-name id name)
         (remhash buffer agent-session-manager--pending-names))))
   agent-session-manager--pending-names))

(defun agent-session-manager-copy-id ()
  "Copy the ACP id of the session on this line."
  (interactive)
  (let ((id (alist-get :id (agent-session-manager--session-at-point))))
    (unless id
      (user-error "Session has no id yet"))
    (kill-new id)
    (message "Copied %s" id)))

(defun agent-session-manager-kill-buffer ()
  "Kill the buffer of the session on this line, leaving disk alone."
  (interactive)
  (let ((buffer (alist-get :buffer (agent-session-manager--session-at-point))))
    (unless (buffer-live-p buffer)
      (user-error "Session has no buffer"))
    (kill-buffer buffer)
    (agent-session-manager-refresh)))

(defun agent-session-manager-mark-delete ()
  "Mark the session on this line for deletion."
  (interactive)
  (let ((session (agent-session-manager--session-at-point)))
    (unless (alist-get :id session)
      (user-error "Session has no id yet, so it cannot be marked"))
    (cl-pushnew (alist-get :id session) agent-session-manager--marked :test #'equal)
    (agent-session-manager--redraw)
    (forward-line 1)))

(defun agent-session-manager-unmark ()
  "Remove the mark from this line."
  (interactive)
  (let ((session (agent-session-manager--session-at-point)))
    (setq agent-session-manager--marked
          (delete (alist-get :id session) agent-session-manager--marked))
    (agent-session-manager--redraw)
    (forward-line 1)))

(defun agent-session-manager-unmark-all ()
  "Remove every mark in this buffer."
  (interactive)
  (if (null agent-session-manager--marked)
      (message "Nothing marked")
    (setq agent-session-manager--marked nil)
    (agent-session-manager--redraw)))

(defun agent-session-manager--marked-sessions ()
  "Return the sessions currently marked for deletion."
  (let (sessions)
    (dolist (entry tabulated-list-entries)
      (let ((id (car entry)))
        (when (and (not (agent-session-manager--group-p id))
                   (member (alist-get :id id) agent-session-manager--marked))
          (push id sessions))))
    (nreverse sessions)))

(defun agent-session-manager--delete-sessions (sessions)
  "Delete SESSIONS from disk, after one confirmation listing them."
  (unless sessions
    (user-error "Nothing to delete"))
  (when (seq-find (lambda (session) (null (alist-get :id session))) sessions)
    (user-error "A session has no id yet, so it cannot be deleted"))
  (unless (yes-or-no-p
           (format "Delete %d session(s)? %s "
                   (length sessions)
                   (mapconcat (lambda (session) (alist-get :name session))
                              sessions ", ")))
    (user-error "Nothing deleted"))
  (dolist (session sessions)
    (let ((buffer (alist-get :buffer session))
          (backend (agent-session-manager--backend
                    (alist-get :agent session))))
      (unless backend
        (error "No backend for agent %s" (alist-get :agent session)))
      (when (buffer-live-p buffer)
        ;; Forget it first: killing an ephemeral shell would otherwise try to
        ;; delete the same session a second time.
        (remhash buffer agent-session-manager--ephemeral)
        (kill-buffer buffer))
      (funcall (plist-get backend :delete) session)
      (agent-session-manager--save-name (alist-get :id session) nil)
      (agent-session-manager--archive-id (alist-get :id session) nil)
      (setq agent-session-manager--marked
            (delete (alist-get :id session) agent-session-manager--marked))))
  (message "Deleted %d session(s)" (length sessions))
  (agent-session-manager-refresh))

(defun agent-session-manager-execute ()
  "Delete every marked session."
  (interactive)
  (agent-session-manager--delete-sessions
   (or (agent-session-manager--marked-sessions)
       (user-error "Nothing marked"))))

(defun agent-session-manager-delete ()
  "Delete the session on this line, without marking it first."
  (interactive)
  (agent-session-manager--delete-sessions
   (list (agent-session-manager--session-at-point))))


(defun agent-session-manager-keep ()
  "Keep the throwaway session on this line, so it outlives its buffer."
  (interactive)
  (let* ((session (agent-session-manager--session-at-point))
         (buffer (alist-get :buffer session)))
    (unless (and (buffer-live-p buffer)
                 (gethash buffer agent-session-manager--ephemeral))
      (user-error "Not a throwaway session"))
    (remhash buffer agent-session-manager--ephemeral)
    (with-current-buffer buffer
      (remove-hook 'kill-buffer-hook
                   #'agent-session-manager--delete-ephemeral t))
    (message "Keeping %s" (alist-get :name session))
    (agent-session-manager-refresh)))

;;;; The archive

(defun agent-session-manager-archive ()
  "Archive the session on this line, or bring it back from the archive."
  (interactive)
  (let* ((session (agent-session-manager--session-at-point))
         (id (alist-get :id session))
         (in-archive (eq agent-session-manager--view 'archived)))
    (unless id
      (user-error "Session has no id yet, so it cannot be archived"))
    (when (and (not in-archive) (buffer-live-p (alist-get :buffer session)))
      (user-error "Session is open; close it with k before archiving"))
    (agent-session-manager--archive-id id (not in-archive))
    (message (if in-archive "Brought %s back" "Archived %s")
             (alist-get :name session))
    (agent-session-manager-refresh)))

(defun agent-session-manager--set-view (view)
  "Show VIEW in this buffer, which drops any marks."
  (unless (eq view agent-session-manager--view)
    (when agent-session-manager--marked
      (message "Marks cleared"))
    (setq agent-session-manager--marked nil)
    (setq agent-session-manager--view view))
  (agent-session-manager-refresh))

(defun agent-session-manager-show-archive ()
  "Show the archived sessions."
  (interactive)
  (agent-session-manager--set-view 'archived))

(defun agent-session-manager-show-recent ()
  "Show the sessions that are not archived."
  (interactive)
  (agent-session-manager--set-view 'recent))


;;;; Mode

(transient-define-prefix agent-session-manager-menu ()
  "Every command the session list understands."
  [["Open"
    ("RET" "open or resume" agent-session-manager-visit)
    ("M-RET" "resume, pick agent" agent-session-manager-visit-with-agent)
    ("k" "close buffer, keep session" agent-session-manager-kill-buffer)]
   ["New"
    ("n" "on a file" agent-session-manager-new)
    ("M-n" "on a file, pick agent" agent-session-manager-new-with-agent)
    ("t" "throwaway" agent-session-manager-new-temp)
    ("M-t" "throwaway on a file" agent-session-manager-new-temp-on-file)
    ("s" "keep this throwaway" agent-session-manager-keep)]]
  [["Delete"
    ("d" "mark" agent-session-manager-mark-delete)
    ("u" "unmark" agent-session-manager-unmark)
    ("U" "unmark all" agent-session-manager-unmark-all)
    ("x" "delete marked" agent-session-manager-execute)
    ("D" "delete this one" agent-session-manager-delete)]
   ["Archive"
    ("a" "archive or bring back" agent-session-manager-archive)
    ("A" "show archive" agent-session-manager-show-archive)
    ("R" "show recent" agent-session-manager-show-recent)]
   ["Other"
    ("r" "rename" agent-session-manager-rename)
    ("w" "copy session id" agent-session-manager-copy-id)
    ("TAB" "fold project" agent-session-manager-toggle-group)
    ("g" "refresh" agent-session-manager-refresh)
    ("q" "quit" quit-window)]])

(defvar-keymap agent-session-manager-mode-map
  :doc "Keymap for `agent-session-manager-mode'."
  "RET" #'agent-session-manager-visit
  "M-RET" #'agent-session-manager-visit-with-agent
  "TAB" #'agent-session-manager-toggle-group
  "n" #'agent-session-manager-new
  "M-n" #'agent-session-manager-new-with-agent
  "s" #'agent-session-manager-keep
  "t" #'agent-session-manager-new-temp
  "M-t" #'agent-session-manager-new-temp-on-file
  "r" #'agent-session-manager-rename
  "d" #'agent-session-manager-mark-delete
  "u" #'agent-session-manager-unmark
  "U" #'agent-session-manager-unmark-all
  "x" #'agent-session-manager-execute
  "D" #'agent-session-manager-delete
  "a" #'agent-session-manager-archive
  "A" #'agent-session-manager-show-archive
  "R" #'agent-session-manager-show-recent
  "k" #'agent-session-manager-kill-buffer
  "w" #'agent-session-manager-copy-id
  "g" #'agent-session-manager-refresh
  "h" #'agent-session-manager-menu
  "?" #'agent-session-manager-menu
  "q" #'quit-window)

(define-derived-mode agent-session-manager-mode tabulated-list-mode
  "Agent Sessions"
  "Mode for the agent session list."
  ;; Columns are not sortable: sorting would scatter the project headings,
  ;; which are entries like any other.
  (setq tabulated-list-format
        [("Status" 10 nil)
         ("Name" 50 nil)
         ("Agent" 10 nil)
         ("Model" 22 nil)
         ("Created" 17 nil)
         ("Updated" 16 nil)])
  (setq tabulated-list-padding 2)
  (setq tabulated-list-sort-key nil)
  (setq-local tabulated-list-printer #'agent-session-manager--print-entry)
  (tabulated-list-init-header))

;;;###autoload
(defun agent-session-manager ()
  "Show the agent session list."
  (interactive)
  (let ((buffer (get-buffer-create "*agent sessions*")))
    (with-current-buffer buffer
      (unless (derived-mode-p 'agent-session-manager-mode)
        (agent-session-manager-mode))
      (agent-session-manager--flush-pending-names)
      (agent-session-manager-refresh))
    (pop-to-buffer buffer)))

(provide 'agent-session-manager)

;;; agent-session-manager.el ends here
