#!/usr/bin/env elle
(elle/epoch 22)
;; elle-graph.lisp — print N-Triples for Elle files, as the server writes
;; them: each file is analyzed by the compiler, and std/rdf/elle writes its
;; functions, signals, captures and call edges.
;;
;; Usage:
;;   elle elle-graph.lisp FILE...     # these files; one that fails stops the run
;;   elle elle-graph.lisp             # graph.lisp's Elle files; one that fails is skipped

(def graph ((import "./graph")))
(def args (sys/args))

(print (graph:collect "elle-graph"
                      (if (empty? args) (graph:files graph:elle-globs) args)
                      (not (empty? args))
                      (fn [path] (graph:elle-triples (graph:analyze path) path))))
