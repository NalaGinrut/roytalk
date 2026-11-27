;; Controller api of roytalk: the author's read-only API.
;; For the author's own tools: what readers sent in and what they asked.
;; Authorization: Bearer <token from /admin/tokens>. No public API exists and
;; nothing can be posted through here.
;; Copyright (C) 2026 Roy. GPLv3 or later.
(define-artanis-controller api) ; DO NOT REMOVE THIS LINE!!!

(use-modules (srfi srfi-1)
             (json)
             (web request)
             (roytalk util) (roytalk settings) (roytalk db) (roytalk web)
             (app models api_tokens) (app models submissions) (app models questions))

(define (bearer rc)
  (let ((v (assq-ref (request-headers (rc-req rc)) 'authorization)))
    (cond
     ;; Guile parses the header into (bearer . "token") or similar shapes.
     ((and (pair? v) (symbol? (car v)) (string? (cdr v))) (cdr v))
     ((and (pair? v) (symbol? (car v)) (pair? (cdr v))) (->str (cadr v)))
     ((string? v) (let ((p (string-split v #\space)))
                    (and (= (length p) 2) (string-ci=? (car p) "bearer") (cadr p))))
     (else #f))))

(define (authorised? rc)
  (let ((tok (bearer rc)))
    (and (string? tok)
         (string-prefix? "rt_" tok)
         (let ((id (authorise-api-token! rc (sha256-hex tok))))
           (and id #t)))))

(define (since rc)
  ;; ?since=2026-11-01T00:00:00Z (anything PostgreSQL reads as a timestamp)
  (or (query-ref rc "since") "1970-01-01T00:00:00Z"))

(define (limit rc)
  (let ((n (string->number (or (query-ref rc "limit") "200"))))
    (if (and n (> n 0)) (min n 1000) 200)))

(define (deny)
  (emit-json '(("error" . "unauthorised")) #:status 401
             #:headers '((www-authenticate . ((bearer (realm . "roytalk")))))))

(get "/api/v1/submissions"
  #:rate-limit `(,(lambda (rc) (client-ip rc)) 120 60)
  (lambda (rc)
    (if (not (authorised? rc))
        (deny)
        (let ((rows (api-submissions rc (since rc) (limit rc))))
          (emit-json `(("items" . ,(list->vector (map (lambda (r) (map (lambda (kv) (if (cdr kv) kv (cons (car kv) 'null))) r)) rows)))
                       ("next_since" . ,(if (pair? rows) (row-ref (last rows) "created_at") 'null))))))))

(get "/api/v1/questions"
  #:rate-limit `(,(lambda (rc) (client-ip rc)) 120 60)
  (lambda (rc)
    (if (not (authorised? rc))
        (deny)
        (let ((rows (api-questions rc (since rc) (limit rc))))
          (emit-json `(("items" . ,(list->vector
                                    (map (lambda (r)
                                           (map (lambda (kv)
                                                  (cond ((equal? (car kv) "hidden") kv)
                                                        ((cdr kv) kv)
                                                        (else (cons (car kv) 'null))))
                                                r))
                                         rows)))
                       ("next_since" . ,(if (pair? rows) (row-ref (last rows) "created_at") 'null))))))))

;; ------------------------------------------------------------------ discovery
;; The API describes itself so an agent can find it without a human. The home
;; page advertises /openapi.json and the catalog with RFC 8288 Link headers
;; (app/controllers/index.scm); the catalog is the RFC 9727 linkset below.

(define openapi-parameters
  (vector
   '(("name" . "since")
     ("in" . "query")
     ("description" . "Return records created after this timestamp.")
     ("required" . #f)
     ("schema" . (("type" . "string")
                  ("format" . "date-time")
                  ("default" . "1970-01-01T00:00:00Z"))))
   '(("name" . "limit")
     ("in" . "query")
     ("description" . "The most records to return.")
     ("required" . #f)
     ("schema" . (("type" . "integer")
                  ("minimum" . 1)
                  ("maximum" . 1000)
                  ("default" . 200))))))

(define (openapi-operation id summary schema)
  `(("get" .
     (("operationId" . ,id)
      ("summary" . ,summary)
      ("parameters" . ,openapi-parameters)
      ("responses"
       . (("200" . (("description" . "A page of records, oldest first.")
                    ("content"
                     . (("application/json"
                         . (("schema" . (("$ref" . ,schema)))))))))
          ("401" . (("$ref" . "#/components/responses/Unauthorised")))
          ("429" . (("description" . "Too many requests; retry later.")))))))))

(define (openapi-paths)
  `(("/api/v1/submissions"
     . ,(openapi-operation "listSubmissions"
                           "List the links readers sent in."
                           "#/components/schemas/SubmissionsPage"))
    ("/api/v1/questions"
     . ,(openapi-operation "listQuestions"
                           "List the questions and replies readers posted."
                           "#/components/schemas/QuestionsPage"))))

(define (openapi-components)
  '(("securitySchemes"
     . (("bearerAuth"
         . (("type" . "http")
            ("scheme" . "bearer")
            ("description" . "A token from /admin/tokens, sent as Authorization: Bearer rt_...")))))
    ("responses"
     . (("Unauthorised"
         . (("description" . "The bearer token is missing, unknown or revoked.")
            ("headers"
             . (("WWW-Authenticate" . (("schema" . (("type" . "string")))))))
            ("content"
             . (("application/json"
                 . (("schema" . (("$ref" . "#/components/schemas/Error")))))))))))
    ("schemas"
     . (("Error"
         . (("type" . "object")
            ("required" . #("error"))
            ("properties" . (("error" . (("type" . "string")))))))
        ("Submission"
         . (("type" . "object")
            ("properties"
             . (("id" . (("type" . "integer")))
                ("url" . (("type" . "string") ("format" . "uri")))
                ("url_norm" . (("type" . "string")))
                ("note" . (("type" . "string")))
                ("status" . (("type" . "string")
                             ("enum" . #("received" "used" "dismissed"))))
                ("handle" . (("type" . "string")))
                ("post_slug" . (("type" . #("string" "null"))))
                ("same_link_count" . (("type" . "integer")))
                ("created_at" . (("type" . "string") ("format" . "date-time")))))))
        ("SubmissionsPage"
         . (("type" . "object")
            ("properties"
             . (("items" . (("type" . "array")
                            ("items" . (("$ref" . "#/components/schemas/Submission")))))
                ("next_since" . (("type" . #("string" "null"))))))))
        ("Question"
         . (("type" . "object")
            ("properties"
             . (("id" . (("type" . "integer")))
                ("parent_id" . (("type" . #("integer" "null"))))
                ("merged_into" . (("type" . #("integer" "null"))))
                ("body" . (("type" . "string")))
                ("quote_exact" . (("type" . #("string" "null"))))
                ("hidden" . (("type" . "boolean")))
                ("handle" . (("type" . "string")))
                ("reply_to" . (("type" . #("string" "null"))))
                ("post_slug" . (("type" . "string")))
                ("post_title" . (("type" . "string")))
                ("created_at" . (("type" . "string") ("format" . "date-time")))))))
        ("QuestionsPage"
         . (("type" . "object")
            ("properties"
             . (("items" . (("type" . "array")
                            ("items" . (("$ref" . "#/components/schemas/Question")))))
                ("next_since" . (("type" . #("string" "null"))))))))))))

(define (openapi-document)
  `(("openapi" . "3.1.0")
    ("info" . (("title" . "roytalk author API")
               ("version" . "1.0.0")
               ("description" . "Read-only JSON API for the author's own tools: what readers sent in, and what they asked. Every request needs a bearer token.")
               ("license" . (("name" . "GPL-3.0-or-later")
                             ("identifier" . "GPL-3.0-or-later")))))
    ("servers" . ,(vector `(("url" . ,(base-url)))))
    ("security" . ,(vector '(("bearerAuth" . #()))))
    ("paths" . ,(openapi-paths))
    ("components" . ,(openapi-components))))

;; Artanis compiles a route string straight into an irregex, escaping nothing
;; but :params (artanis/oht.scm, compile-rule). A bare "." therefore matches
;; any character, so escape it to match the real path only.
(get "/openapi\\.json"
  (lambda (rc)
    (emit-text (scm->json-string (openapi-document))
               #:type 'application/json
               #:headers (public-cache))))

(define (api-catalog-document)
  `(("linkset"
     . ,(vector
         `(("anchor" . ,(absolute-url "/api/v1"))
           ("service-desc"
            . ,(vector `(("href" . ,(absolute-url "/openapi.json"))
                         ("type" . "application/json"))))
           ("service-doc"
            . ,(vector `(("href" . ,(absolute-url "/about"))
                         ("type" . "text/html")))))))))

;; RFC 9727 also requires the HEAD response to carry the api-catalog link
;; relation; Artanis answers HEAD from this same handler, so one header does
;; for both methods. Both dots are escaped for the reason above.
(get "/\\.well-known/api-catalog"
  (lambda (rc)
    (emit-text (scm->json-string (api-catalog-document))
               #:type 'application/linkset+json
               #:headers (append (public-cache)
                                 '((link . "</.well-known/api-catalog>; rel=\"api-catalog\""))))))
