(elle/epoch 22)
;; graph.lisp — the triples the server and the graph scripts write, and the
;; files they read them from. Elle's std/rdf/elle and std/rdf/rust define
;; the schema; this module only picks the files and joins the pieces.
;;
;; Usage:
;;   (def graph ((import "./graph")))
;;   (graph:elle-triples (graph:analyze "lib/glob.lisp") "lib/glob.lisp")
;;   (when graph:rust? (graph:rust-triples "src/main.rs"))
;;   (graph:files graph:rust-globs)

(fn []
  (def glob ((import "std/glob")))
  (def rdf ((import "std/rdf/elle")))

  ;; The syn plugin is optional: without it there is no Rust graph.
  (def rust-rdf
    (let [[ok? syn] (protect (import "plugin/syn"))]
      (when ok? ((import "std/rdf/rust") syn))))

  (def elle-globs
    ["*.lisp" "lib/**/*.lisp" "src/**/*.lisp" "tests/**/*.lisp"
     "demos/**/*.lisp" "tools/**/*.lisp"])

  (def rust-globs
    ["src/**/*.rs" "plugins/*/src/**/*.rs" "tests/**/*.rs"
     "benches/**/*.rs" "patches/**/*.rs"])

  (defn files [globs]
    "The files under the working directory that GLOBS match, each once, in
     the order the globs find them."
    (def seen @||)
    (def out @[])
    (each pattern in globs
      (each f in (glob:glob pattern)
        (unless (contains? seen f)
          (put seen f)
          (push out f))))
    (freeze out))

  (defn analyze [path]
    "The compiler's analysis of the Elle file at PATH."
    (compile/analyze (file/read path) {:file path}))

  (defn elle-triples [analysis path]
    "N-Triples for an analyzed Elle file, named PATH in the graph."
    (rdf:file analysis path))

  (defn rust-triples [path]
    "N-Triples for the Rust file at PATH: its items, and the links from each
     Elle primitive it implements. Needs the syn plugin."
    (when (nil? rust-rdf)
      (error {:error :unavailable :message "the Rust graph needs the syn plugin (plugin/syn)"}))
    (string (rust-rdf:file path) (rust-rdf:primitive-links path)))

  (defn message-of [e]
    "The message of an error value: its :message, or the value as text."
    (if (struct? e) (or (get e :message) (string e)) (string e)))

  (defn collect [tool paths fail-fast? triples-of]
    "The N-Triples TRIPLES-OF answers for each of PATHS, joined. A path that
     fails stops the process with status 1 when FAIL-FAST?, and is named on
     stderr and skipped otherwise. TOOL names the caller in each message."
    (def out @"")
    (each path in paths
      (let [[ok? triples] (protect (triples-of path))]
        (cond
          ok?        (push out triples)
          fail-fast? (begin
                       (eprintln tool ": " path ": " (message-of triples))
                       (sys/exit 1))
          true       (eprintln tool ": skipped " path ": " (message-of triples)))))
    (freeze out))

  {:rust? (not (nil? rust-rdf))
   :elle-globs elle-globs
   :rust-globs rust-globs
   :files files
   :analyze analyze
   :primitive-triples rdf:primitives
   :elle-triples elle-triples
   :rust-triples rust-triples
   :encode-name rdf:encode-name
   :message-of message-of
   :collect collect})
