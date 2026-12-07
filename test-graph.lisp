#!/usr/bin/env elle
(elle/epoch 22)
;; test-graph.lisp — integration test for the graph scripts: elle-graph,
;; rust-graph, load-all and demo-queries.
;;
;; The scripts must write the triples Elle's std/rdf modules write, the
;; schema the server writes, so each script's output is compared with the
;; module's own for the same file.
;;
;; Usage:
;;   elle test-graph.lisp                          # elle on the PATH
;;   elle test-graph.lisp ../target/release/elle

(def t ((import "./test-lib")))
(def check t:check)
(def ox (import "plugin/oxigraph"))
(def syn (import "plugin/syn"))
(def rdf ((import "std/rdf/elle")))
(def rust-rdf ((import "std/rdf/rust") syn))

(println "── MCP graph scripts test ──")
(println "  elle-bin:  " (t:elle-bin))

(defn run-script [cwd script & args]
  "Run SCRIPT of this repository with ARGS in directory CWD. Answers
   {:exit :stdout :stderr}."
  (subprocess/system (t:elle-bin) [(t:path-of script) ...args] {:cwd cwd}))

(defn report [result]
  "A failure message from a script's result."
  (string "exit " (get result :exit) "; stderr: " (get result :stderr)))

(def here (t:path-of "."))
(def sample-lisp (t:path-of "fixtures/sample.lisp"))
(def sample-rs (t:path-of "fixtures/sample.rs"))

;; ── elle-graph ──────────────────────────────────────────────────────────

(def elle-triples
  (rdf:file (compile/analyze (file/read sample-lisp) {:file sample-lisp})
            sample-lisp))

(let [r (run-script here "elle-graph.lisp" sample-lisp)]
  (check "elle-graph: succeeds" (= (get r :exit) 0) (report r))
  (check "elle-graph: writes what std/rdf/elle writes"
    (= (string/trim (get r :stdout)) (string/trim elle-triples))
    (get r :stdout)))

(let [r (run-script here "elle-graph.lisp" "fixtures/no-such-file.lisp")]
  (check "elle-graph: a file it cannot read fails, and is named"
    (and (not (= (get r :exit) 0)) (string/contains? (get r :stderr) "no-such-file.lisp"))
    (report r)))

;; ── rust-graph ──────────────────────────────────────────────────────────

(def rust-triples
  (string (rust-rdf:file sample-rs)
          (rust-rdf:primitive-links sample-rs)))

(let [r (run-script here "rust-graph.lisp" sample-rs)]
  (check "rust-graph: succeeds" (= (get r :exit) 0) (report r))
  (check "rust-graph: writes what std/rdf/rust writes"
    (= (string/trim (get r :stdout))
       (string/trim rust-triples))
    (get r :stdout)))

;; ── load-all and demo-queries ───────────────────────────────────────────

(defn ask [store query]
  "Answer an ASK QUERY against STORE."
  (= true (ox:query store query)))

(with-temp-dir dir
  (file/mkdir-all (path/join dir "src"))
  (file/write (path/join dir "sample.lisp") (file/read sample-lisp))
  (file/write (path/join dir "src/sample.rs") (file/read sample-rs))
  (def store-path (path/join dir "store"))

  (let [r (run-script dir "load-all.lisp" "--" store-path)]
    (check "load-all: succeeds" (= (get r :exit) 0) (report r)))

  (let [store (ox:store-open store-path)]
    (check "load-all: loads the primitives"
      (ask store "ASK { <urn:elle:fn:string> a <urn:elle:Primitive> }") "no string primitive")
    (check "load-all: loads the analyzed Elle file"
      (ask store (string "ASK { <urn:elle:fn:make-counter> <urn:elle:file> \"sample.lisp\" ; "
                         "<urn:elle:signal-silent> \"true\" }"))
      "no silent make-counter from sample.lisp")
    (check "load-all: loads the Rust file"
      (ask store "ASK { <urn:rust:fn:distance> a <urn:rust:Fn> ; <urn:rust:calls> <urn:rust:fn:abs> }")
      "no Rust fn distance"))

  (def nt (path/join dir "sample.nt"))
  (file/write nt elle-triples)
  (let [r (run-script here "demo-queries.lisp" nt)]
    (check "demo-queries: succeeds" (= (get r :exit) 0) (report r))
    (check "demo-queries: lists the silent function"
      (string/contains? (get r :stdout) "make-counter") (get r :stdout)))

  (let [r (run-script here "demo-queries.lisp")]
    (check "demo-queries: without a file it fails and says how to run it"
      (and (not (= (get r :exit) 0)) (string/contains? (get r :stderr) "usage"))
      (report r))))

(println "")
(println "all graph script tests passed.")
