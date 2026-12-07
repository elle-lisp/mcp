#!/usr/bin/env elle
(elle/epoch 22)
;; load-all.lisp — fill an oxigraph store with the graph the server builds:
;; every primitive, every Elle file graph.lisp names, analyzed, and every
;; Rust file it names when the syn plugin is built. A file that fails is
;; named on stderr and skipped.
;;
;; Usage:
;;   elle load-all.lisp                  # store in .elle-mcp/store
;;   elle load-all.lisp -- /path/to/store

(def ox (import "plugin/oxigraph"))
(def graph ((import "./graph")))

(def store-path
  (let [args (filter (fn [a] (not (= a "--"))) (sys/args))]
    (if (empty? args) ".elle-mcp/store" (first args))))

(file/mkdir-all store-path)
(def store (ox:store-open store-path))

(defn load [what triples]
  "Load TRIPLES into the store, and say how much WHAT came to."
  (ox:load store triples :ntriples)
  (eprintln "load-all: " what))

(load "primitives" (graph:primitive-triples))

(let [files (graph:files graph:elle-globs)]
  (load (string (length files) " Elle files")
        (graph:collect "load-all" files false
                       (fn [path] (graph:elle-triples (graph:analyze path) path)))))

(if graph:rust?
  (let [files (graph:files graph:rust-globs)]
    (load (string (length files) " Rust files")
          (graph:collect "load-all" files false graph:rust-triples)))
  (eprintln "load-all: no Rust graph; the syn plugin (plugin/syn) is not built"))

(ox:store-flush store)
(eprintln "load-all: store at " store-path)
