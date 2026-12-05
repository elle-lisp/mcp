#!/usr/bin/env elle
(elle/epoch 22)
;; demo-queries.lisp — load an N-Triples file into a store in memory, and
;; print the answers to sample SPARQL queries over the Elle schema.
;;
;; Usage:
;;   elle elle-graph.lisp > graph.nt
;;   elle demo-queries.lisp graph.nt

(def ox (import "plugin/oxigraph"))

(def args (sys/args))
(when (empty? args)
  (eprintln "usage: elle demo-queries.lisp FILE.nt")
  (sys/exit 1))

(def store (ox:store-new))
(ox:load store (file/read (first args)) :ntriples)

(defn show [heading query]
  "Print HEADING, then the rows QUERY answers as JSON."
  (println (string/format "── {} ──" heading))
  (println (json/pretty (ox:query store query)))
  (println))

(show "Entities by type"
      "SELECT ?type (COUNT(*) AS ?count)
       WHERE { ?s a ?type }
       GROUP BY ?type ORDER BY DESC(?count)")

(show "Functions per file"
      "SELECT ?file (COUNT(*) AS ?fns)
       WHERE { ?s a <urn:elle:Fn> ; <urn:elle:file> ?file }
       GROUP BY ?file ORDER BY DESC(?fns) LIMIT 10")

(show "Silent functions"
      "SELECT ?name ?file
       WHERE { ?s a <urn:elle:Fn> ; <urn:elle:name> ?name ; <urn:elle:file> ?file ;
                  <urn:elle:signal-silent> \"true\" }
       ORDER BY ?file ?name")

(show "Functions that do I/O"
      "SELECT ?name ?file
       WHERE { ?s a <urn:elle:Fn> ; <urn:elle:name> ?name ; <urn:elle:file> ?file ;
                  <urn:elle:signal-io> \"true\" }
       ORDER BY ?file ?name")

(show "Most called functions"
      "SELECT ?name (COUNT(?caller) AS ?callers)
       WHERE { ?caller <urn:elle:calls> ?f . ?f <urn:elle:name> ?name }
       GROUP BY ?name ORDER BY DESC(?callers) LIMIT 15")

(show "Functions that close over a boxed binding"
      "SELECT DISTINCT ?name ?file
       WHERE { ?s a <urn:elle:Fn> ; <urn:elle:name> ?name ; <urn:elle:file> ?file ;
                  <urn:elle:capture-kind> \"lbox\" }
       ORDER BY ?file ?name")

(show "Functions without a docstring"
      "SELECT ?name ?file
       WHERE { ?s a <urn:elle:Fn> ; <urn:elle:name> ?name ; <urn:elle:file> ?file .
               FILTER NOT EXISTS { ?s <urn:elle:doc> ?doc } }
       ORDER BY ?file ?name")

(show "Names defined in more than one file"
      "SELECT ?name (COUNT(DISTINCT ?file) AS ?files)
       WHERE { ?s <urn:elle:name> ?name ; <urn:elle:file> ?file }
       GROUP BY ?name HAVING (COUNT(DISTINCT ?file) > 1)
       ORDER BY DESC(?files)")
