;;  roytalk -- the Markdown edition of an essay, for readers that ask for it.
;;  Copyright (C) 2026 Roy
;;  GPLv3 or later.
;;
;;  An essay is written in Markdown already, so nothing is converted here: the
;;  front matter is added, links and images into this site are made absolute,
;;  and the body is printed as the author wrote it. Browsers still get the
;;  rendered HTML; see posts.scm for the negotiation.

(define-module (roytalk markdown)
  #:use-module (ice-9 regex)
  #:use-module (srfi srfi-1)
  #:use-module (roytalk util)
  #:use-module (roytalk settings)
  #:export (markdown-accept?
            post->markdown))

;; ------------------------------------------------------------------ negotiation

;; Accept: text/markdown, text/html, */*  -> Markdown (equal q, listed first)
;; a browser's Accept, which starts with text/html -> HTML
;; no Accept, or only */* -> HTML
;; anything with no text/html at all -> Markdown
;;
;; Only the Accept header decides; the User-Agent never does, so a browser
;; and Googlebot keep getting HTML.

(define (accept-q param)
  "The q value in a media-range parameter, or #f when PARAM is not q."
  (let ((p (string-trim-both param)))
    (and (>= (string-length p) 2)
         (string-prefix? "q=" (string-downcase p))
         (let ((n (string->number (substring p 2))))
           (and n (max 0.0 (min 1.0 n)))))))

(define (parse-media-range item)
  "(type . q) for one comma-separated range, or #f when malformed."
  (let* ((parts (string-split item #\;))
         (type (string-downcase (string-trim-both (car parts))))
         (qs (filter-map accept-q (cdr parts))))
    (and (string-index type #\/)
         (cons type (if (null? qs) 1.0 (car qs))))))

(define (best-range ranges pred)
  "The highest q of a range matching PRED, with its position: (q . index)."
  (let loop ((rs ranges) (i 0) (best #f))
    (cond
     ((null? rs) best)
     ((and (pred (caar rs))
           (or (not best) (> (cdar rs) (car best))))
      (loop (cdr rs) (+ i 1) (cons (cdar rs) i)))
     (else (loop (cdr rs) (+ i 1) best)))))

(define (markdown-media? type) (member type '("text/markdown" "text/x-markdown")))
(define (html-media? type) (member type '("text/html" "application/xhtml+xml")))
(define (wild-media? type) (member type '("*/*" "text/*")))

(define (param-q params)
  "The q of a parsed parameter list, as parts per thousand, or #f."
  (let loop ((ps params))
    (cond ((null? ps) #f)
          ((and (pair? (car ps)) (eq? (caar ps) 'q)) (cdar ps))
          (else (loop (cdr ps))))))

(define (accept-ranges accept)
  "Normalise ACCEPT to ((type . q) ...), keeping the header's order.
It may be the raw string (tests, other servers) or what Guile's (web http)
already parsed: ((type (q . 800) ...) ...), q in thousandths."
  (cond
   ((not accept) '())
   ((string? accept)
    (filter-map parse-media-range (string-split accept #\,)))
   ((list? accept)
    (filter-map (lambda (item)
                  (and (pair? item)
                       (symbol? (car item))
                       (let ((type (string-downcase (symbol->string (car item))))
                             (q (param-q (cdr item))))
                         (and (string-index type #\/)
                              (cons type (if q (/ q 1000.0) 1.0))))))
                accept))
   (else '())))

(define (markdown-accept? accept)
  "True when ACCEPT asks for Markdown rather than HTML."
  (let* ((ranges (accept-ranges accept))
         (md (best-range ranges markdown-media?))
         (html (best-range ranges html-media?))
         (wild (best-range ranges wild-media?)))
    (and (pair? ranges)
         (cond
          ((not (or html wild)) #t)       ; text/html is not acceptable
          ((not md) #f)                   ; HTML is acceptable, Markdown not asked for
          (else
           (let ((q-md (car md))
                 (q-html (if html (car html) (car wild))))
             (cond
              ((> q-md q-html) #t)
              ((< q-md q-html) #f)
              ;; Equal q: an explicit range beats */*, and otherwise the
              ;; range listed first wins.
              (html (< (cdr md) (cdr html)))
              (else #t))))))))

;; ------------------------------------------------------------------ YAML

(define (yaml-string s)
  "A double-quoted YAML scalar. Titles and deks are the author's own text and
may contain colons, quotes or a newline, so they are always quoted."
  (call-with-output-string
   (lambda (p)
     (display "\"" p)
     (string-for-each
      (lambda (c)
        (case c
          ((#\\) (display "\\\\" p))
          ((#\") (display "\\\"" p))
          ((#\newline) (display "\\n" p))
          ((#\return) (display "\\r" p))
          ((#\tab) (display "\\t" p))
          (else
           (if (< (char->integer c) 32)
               (format p "\\x~2,'0x" (char->integer c))
               (write-char c p)))))
      (->str s))
     (display "\"" p))))

(define (one-line s)
  "Squeeze whitespace, so a stray newline cannot break the heading."
  (string-trim-both
   (regexp-substitute/global #f "[[:space:]]+" (->str s) 'pre " " 'post)))

;; ------------------------------------------------------------------ absolute urls

;; The source was written for the rendered page, where /img/upload/... is
;; enough. A Markdown reader may be anywhere, so internal targets get the site
;; as a prefix; external links are left alone.

(define *inline-link*
  (make-regexp "\\]\\(([ \t]*)(/[^/)[:space:]][^)[:space:]]*)"))
(define *inline-angle*
  (make-regexp "\\]\\(([ \t]*)<(/[^/][^>[:space:]]*)>"))
(define *ref-def*
  (make-regexp "^([ ]{0,3}\\[[^]]+\\]:[ \t]*)(/[^/[:space:]][^[:space:]]*)"))
(define *ref-def-angle*
  (make-regexp "^([ ]{0,3}\\[[^]]+\\]:[ \t]*)<(/[^/][^>[:space:]]*)>"))
(define *attr-double*
  (make-regexp "(src|href)=\"(/[^/\"][^\"]*)\"" regexp/icase))
(define *attr-single*
  (make-regexp "(src|href)='(/[^/'][^']*)'" regexp/icase))

(define (absolute-target dest base)
  (if (and (string-prefix? "/" dest) (not (string-prefix? "//" dest)))
      (string-append base dest)
      dest))

(define (absolute-line line base)
  (let* ((line (regexp-substitute/global
                #f *attr-double* line 'pre
                (lambda (m)
                  (string-append (match:substring m 1) "=\""
                                 (absolute-target (match:substring m 2) base) "\""))
                'post))
         (line (regexp-substitute/global
                #f *attr-single* line 'pre
                (lambda (m)
                  (string-append (match:substring m 1) "='"
                                 (absolute-target (match:substring m 2) base) "'"))
                'post))
         (line (regexp-substitute/global
                #f *inline-angle* line 'pre
                (lambda (m)
                  (string-append "](" (match:substring m 1) "<"
                                 (absolute-target (match:substring m 2) base) ">"))
                'post))
         (line (regexp-substitute/global
                #f *inline-link* line 'pre
                (lambda (m)
                  (string-append "](" (match:substring m 1)
                                 (absolute-target (match:substring m 2) base)))
                'post))
         (line (regexp-substitute/global
                #f *ref-def-angle* line 'pre
                (lambda (m)
                  (string-append (match:substring m 1) "<"
                                 (absolute-target (match:substring m 2) base) ">"))
                'post)))
    (regexp-substitute/global
     #f *ref-def* line 'pre
     (lambda (m)
       (string-append (match:substring m 1)
                      (absolute-target (match:substring m 2) base)))
     'post)))

;; Fenced code is the author's text, not prose: a path in it is not a link.

(define *fence*
  (make-regexp "^ {0,3}(`{3,}|~{3,})(.*)$"))

(define (fence-start line)
  (let ((m (regexp-exec *fence* line)))
    (and m
         (let ((run (match:substring m 1)))
           (cons (string-ref run 0) (string-length run))))))

(define (fence-end? line fence)
  (let ((m (regexp-exec *fence* line)))
    (and m
         (let ((run (match:substring m 1)))
           (and (string-null? (string-trim-both (match:substring m 2)))
                (char=? (string-ref run 0) (car fence))
                (>= (string-length run) (cdr fence)))))))

(define (absolute-body md base)
  (let loop ((lines (string-split (->str md) #\newline)) (fence #f) (out '()))
    (if (null? lines)
        (string-join (reverse out) "\n")
        (let ((line (car lines)))
          (cond
           (fence
            (if (fence-end? line fence)
                (loop (cdr lines) #f (cons line out))
                (loop (cdr lines) fence (cons line out))))
           ((fence-start line)
            (loop (cdr lines) (fence-start line) (cons line out)))
           (else
            (loop (cdr lines) #f (cons (absolute-line line base) out))))))))

;; ------------------------------------------------------------------ the edition

(define* (post->markdown #:key slug title dek body published updated tags
                         source-title source-url)
  "The whole Markdown edition of an essay: front matter, heading, body."
  (let* ((base (base-url))
         (canonical (string-append base "/posts/" slug))
         (text (string-trim-right (absolute-body body base) #\newline)))
    (string-append
     "---\n"
     (format #f "title: ~a\n" (yaml-string title))
     (format #f "description: ~a\n" (yaml-string dek))
     (format #f "author: ~a\n" (yaml-string (author-name)))
     "lang: en\n"
     (if (present? published) (format #f "published: ~a\n" published) "")
     (if (present? updated) (format #f "updated: ~a\n" updated) "")
     (format #f "canonical: ~a\n" canonical)
     (format #f "tags: [~a]\n" (string-join (map yaml-string (or tags '())) ", "))
     (if (present? source-url)
         (format #f "source: ~a\n"
                 (yaml-string (if (present? source-title)
                                  (string-append source-title ", " source-url)
                                  source-url)))
         "")
     "---\n\n"
     "# " (one-line title) "\n\n"
     text
     (if (string-null? text) "" "\n\n")
     "Reader questions: " canonical "\n")))
