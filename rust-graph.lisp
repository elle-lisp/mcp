#!/usr/bin/env elle
(elle/epoch 22)
;; rust-graph.lisp — print N-Triples for Rust files, as the server writes
;; them: std/rdf/rust writes each file's items, call edges and primitive
;; links. Needs the syn plugin.
;;
;; Usage:
;;   elle rust-graph.lisp FILE...     # these files; one that fails stops the run
;;   elle rust-graph.lisp             # graph.lisp's Rust files; one that fails is skipped

(def graph ((import "./graph")))
(def args (sys/args))

(unless graph:rust?
  (eprintln "rust-graph: the syn plugin (plugin/syn) is not built")
  (sys/exit 1))

(print (graph:collect "rust-graph"
                      (if (empty? args) (graph:files graph:rust-globs) args)
                      (not (empty? args))
                      graph:rust-triples))
