#!/usr/bin/env elle
(elle/epoch 22)
;; test-oxigraph-load.lisp — the oxigraph plugin loads, and an in-memory
;; store answers a query with the triple put into it. CI runs it before the
;; server tests, so a plugin fault fails here by name.
;;
;; Usage:
;;   elle test-oxigraph-load.lisp

(def ox (import "plugin/oxigraph"))
(def store (ox:store-new))
(ox:update store "INSERT DATA { <http://example.org/a> <http://example.org/b> \"hello\" . }")
(def results (ox:query store "SELECT ?s ?p ?o WHERE { ?s ?p ?o }"))
(assert (= (length results) 1) (string "one triple, got " results))
(assert (= (get (get results 0) :o) [:literal "hello"])
        (string "the triple's object is \"hello\", got " results))
(println "oxigraph plugin OK")
