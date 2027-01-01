;;;; SPDX-FileCopyrightText: Copyright (C) 2026 Anthony Green <green@moxielogic.com>
;;;; SPDX-License-Identifier: GPL-3.0-or-later WITH Classpath-exception-2.0

(in-package :evergreen-compose)

(defun encode-app-state (symbols)
  "Serialize only the application's explicitly selected variables."
  (let ((*package* (find-package :keyword)) (*print-readably* t) (*print-pretty* nil))
    (prin1-to-string
      (list :version 1 :values
            (mapcar (lambda (symbol)
                      (list (package-name (symbol-package symbol)) (symbol-name symbol)
                            (symbol-value symbol))) symbols)))))

(defun restore-app-state (text symbols)
  "Restore versioned data into the whitelist SYMBOLS; malformed data is ignored."
  (when (and text (plusp (length text)))
    (handler-case
        (let* ((*read-eval* nil) (*package* (find-package :keyword))
               (state (read-from-string text)) (entries (getf state :values)))
          (when (and (eql 1 (getf state :version)) (listp entries)
                     (every (lambda (entry) (and (listp entry) (= 3 (length entry))
                                                (stringp (first entry)) (stringp (second entry)))) entries))
            (dolist (symbol symbols)
              (let ((entry (find-if (lambda (entry)
                                     (and (equal (first entry) (package-name (symbol-package symbol)))
                                          (equal (second entry) (symbol-name symbol)))) entries)))
                (when entry (set symbol (third entry)))))
            t))
      (error () nil))))

(defvar *service-submit* nil)
(defvar *service-send* nil
  "Called with (id url kind method content-type body) for a request that is more than a plain GET.")
(defvar *service-requests* (make-hash-table))
(defvar *service-sequence* 0)
(defparameter *http-methods* '(:get :post :put :patch :delete))
(defun request-service (url kind callback &key (method :get) content-type body)
  (unless *service-submit* (error "Network services require a running Compose app"))
  (unless (member method *http-methods*) (error "Unsupported HTTP method ~S" method))
  (unless (or (null body) (stringp body)) (error "An HTTP body must be a string"))
  (when (>= (hash-table-count *service-requests*) 8) (error "Too many pending requests"))
  (let ((id (incf *service-sequence*)))
    (setf (gethash id *service-requests*) callback)
    (handler-case
        (if (and (eq method :get) (null body))
            (funcall *service-submit* id url kind)
            (funcall (or *service-send* (error "This runtime sends only GET requests"))
                     id url kind (string-upcase method) (or content-type "") (or body "")))
      (error (e) (remhash id *service-requests*) (error e)))
    id))
(defun http-get (url callback)
  "Asynchronously fetch HTTPS text. CALLBACK receives (body status error) on the
Lisp worker. Errors have a NIL body; transport failures have status zero.
Requests are limited to 2 MiB and bounded timeouts. Declare INTERNET in the APK."
  (request-service url "text" callback))
(defun http-request (url callback &key (method :get) body content-type)
  "As HTTP-GET, with METHOD one of :GET :POST :PUT :PATCH :DELETE and an optional
string BODY (at most 1 MiB) sent as CONTENT-TYPE. A request with a body is never
replayed after a redirect."
  (request-service url "text" callback :method method :body body :content-type content-type))

;;; JSON. A decoded object is an alist with string keys, an array a vector, true
;;; and false are T and NIL, and null is :NULL. An empty object is NIL, as false
;;; is: test for a key rather than for the object.

(defun json-encode (value &optional stream)
  "Write VALUE as JSON: a string, an integer or other real, T or NIL (true and
false), :NULL, a vector (an array), or an alist with string keys (an object). An
empty object is :EMPTY-OBJECT, since NIL is false. Returns a string when STREAM is NIL."
  (if (null stream)
      (with-output-to-string (out) (json-encode value out))
      (cond ((eq value t) (write-string "true" stream))
            ((null value) (write-string "false" stream))
            ((eq value :null) (write-string "null" stream))
            ((eq value :empty-object) (write-string "{}" stream))
            ((stringp value) (compose-json-string value stream))
            ((integerp value) (princ value stream))
            ((realp value)
             ;; JSON has no ratios and no exponent marker but E, and how PRINC
             ;; writes a double depends on the implementation and on
             ;; *READ-DEFAULT-FLOAT-FORMAT*. Fixed notation is the same everywhere.
             (format stream "~F" (coerce value 'double-float)))
            ((vectorp value)
             (write-char #\[ stream)
             (loop for item across value for i from 0
                   do (when (plusp i) (write-char #\, stream)) (json-encode item stream))
             (write-char #\] stream))
            ((and (consp value) (every (lambda (entry) (and (consp entry) (stringp (car entry)))) value))
             (write-char #\{ stream)
             (loop for (key . item) in value for i from 0
                   do (when (plusp i) (write-char #\, stream))
                      (compose-json-string key stream) (write-char #\: stream) (json-encode item stream))
             (write-char #\} stream))
            (t (error "Not a JSON value: ~S" value)))))

(defun json-get (value &rest path)
  "Follow PATH through decoded JSON: a string names an object's key, an integer
an array's index. NIL when a step is missing."
  (dolist (step path value)
    (setf value (cond ((and (stringp step) (listp value)) (cdr (assoc step value :test #'equal)))
                      ((and (integerp step) (vectorp value) (< -1 step (length value))) (aref value step))
                      (t (return nil))))))

(defun decode-service-json (text)
  "Read the runtime's rendering of a JSON reply. Nothing in it is evaluated."
  ;; In a package that uses COMMON-LISP: read in KEYWORD, t and nil would be :T and :NIL.
  (let ((*read-eval* nil) (*package* (find-package :evergreen-compose)))
    (values (read-from-string text))))

(defun http-json (url callback &key (method :get) (body nil body-p))
  "Exchange JSON over HTTPS. BODY, when given, is encoded by JSON-ENCODE and sent
as application/json. CALLBACK receives (value status error): the decoded reply
(see JSON-GET), or NIL with an error. An empty reply decodes as :NULL."
  (request-service url "json"
    (lambda (text status failure)
      (let ((value nil))
        (when text
          (handler-case (setf value (decode-service-json text))
            (error () (setf failure "Invalid JSON response"))))
        (funcall callback value status failure)))
    :method method
    :body (and body-p (json-encode body))
    :content-type (and body-p "application/json")))
(defun fetch-feed (url callback)
  "Fetch RSS/Atom. CALLBACK receives (items status error); each item is a plist
with :KEY :TITLE :LINK :SUMMARY :AUTHOR :DATE :AUDIO. HTML is reduced to text."
  (request-service url "feed"
    (lambda (body status failure)
      (let ((items nil))
        (when body
          (handler-case (let ((*read-eval* nil)) (setf items (read-from-string body)))
            (error () (setf failure "Invalid feed response"))))
        (funcall callback items status failure)))))
(defun dispatch-service-result (result)
  (destructuring-bind (id status body failure) result
    (let ((callback (gethash id *service-requests*)))
      (when callback
        (remhash id *service-requests*)
        (funcall callback body status failure)
        (invalidate)))))

(defvar *open-url* nil)
(defun open-url (url)
  "Open an HTTP(S) article in the user's browser."
  (when *open-url* (funcall *open-url* url)))
