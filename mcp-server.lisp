#!/usr/bin/env elle
(elle/epoch 22)

;; mcp-server.lisp — MCP server: RDF knowledge graph + semantic analysis.
;; README.md lists the tools and states what each answers.
;;
;; Usage:
;;   elle mcp-server.lisp                        # store in .elle-mcp/store
;;   elle mcp-server.lisp -- /path/to/store      # explicit store path
;;   elle mcp-server.lisp --listen unix:///path/to/sock [-- /path/to/store]
;;   elle mcp-server.lisp --listen tcp://127.0.0.1:7331 [-- /path/to/store]

; ── Stdio + imports ──────────────────────────────────────────────────────
; Capture ports before plugin imports (RocksDB may redirect fds).

(def saved-stdin  (*stdin*))
(def saved-stdout (*stdout*))
(def saved-stderr (*stderr*))

(def ox (import "plugin/oxigraph"))
(def graph ((import "./graph")))
(def portrait-lib ((import "std/portrait")))
(def watch ((import "std/watch")))
(def uuid-lib ((import "std/uuid")))

(def server-version "0.8.0")

; ── Store initialization ─────────────────────────────────────────────────

(defn remove-listen-flags [args]
  "Drop '--', '--listen', and --listen's value from an arg list, so
   store-path parsing sees only real store paths."
  (def out @[])
  (var prev nil)
  (each a in args
    (unless (or (= a "--") (= a "--listen") (= prev "--listen"))
      (push out a))
    (assign prev a))
  out)

(def store-path
  (let [rest (remove-listen-flags (sys/args))]
    (if (empty? rest) ".elle-mcp/store" (first rest))))

(defn nuke-store [path]
  "Delete a corrupt store directory so it can be recreated fresh.
   Refuses to delete if no oxigraph marker file (LOCK) is found."
  (let [names (file/ls path)]
    (unless (empty? names)
      (unless (any? (fn [n] (or (= n "LOCK") (= n "CURRENT"))) names)
        (error {:error :safety
                :message (string "refusing to nuke " path
                          ": does not look like an oxigraph store")}))
      (each n in names
        (file/delete (path/join path n)))))
  nil)

(defn open-store [path]
  "Open the oxigraph store, nuking and recreating if corrupt."
  (file/mkdir-all path)
  (let [[ok? s] (protect (ox:store-open path))]
    (if ok? s
      (begin
        (eprintln "store corrupt, rebuilding: " path)
        (nuke-store path)
        (ox:store-open path)))))

(def store (open-store store-path))

(defn flush-store []
  (ox:store-flush store))

; ── Graph population ─────────────────────────────────────────────────────

(defn populate-primitives []
  "Load Elle primitive triples into the RDF store."
  (ox:load store (graph:primitive-triples) :ntriples)
  (flush-store))

(defn populate-rust []
  "Load the Rust graph: each file's items and primitive links. Yields
   between files so the main loop can process requests. Answers the count
   of files loaded, 0 when the syn plugin is not available."
  (var count 0)
  (when graph:rust?
    (each file in (graph:files graph:rust-globs)
      (when-ok [_ (ox:load store (graph:rust-triples file) :ntriples)]
        (assign count (inc count)))
      (ev/sleep 0))
    (flush-store))
  count)

(defn clear-file-triples [path]
  "Remove all triples for a file from the RDF store."
  (ox:update store
    (string/format "DELETE WHERE {{ ?s <urn:elle:file> \"{}\" . ?s ?p ?o . }}"
      (string/replace path "\\" "\\\\"))))

(defn populate-file [analysis path]
  "Load triples for an analyzed file, replacing any existing.
   Delete-then-load is not atomic, but both are FFI calls (no yield),
   so the gap is crash-only — a crash between them loses triples for
   this file until the next analyze repopulates them."
  (clear-file-triples path)
  (ox:load store (graph:elle-triples analysis path) :ntriples)
  (flush-store))

; ── Analysis cache ───────────────────────────────────────────────────────
; A file has one name everywhere: in the cache, in the graph's
; urn:elle:file, and from the watcher. It is the path relative to the
; working directory, or the absolute path of a file outside it.

(def analysis-cache @{})
(def analyzing-map @{})

(defn file-key [path]
  "The one name of the file at PATH."
  (let [abs (path/absolute path)
        rel (path/relative abs (path/cwd))]
    (if (string/starts-with? rel "..") abs rel)))

(defn get-or-analyze [path]
  "Return the cached analysis of PATH, or analyze the file fresh. A second
   request for a file that is being analyzed is refused, not waited for."
  (let [key (file-key path)
        cached (get analysis-cache key)]
    (cond
      (not (nil? cached)) cached
      (get analyzing-map key)
        (error {:error :busy :message (string key " is being analyzed; ask again")})
      true
        (block
          (put analyzing-map key true)
          (defer (put analyzing-map key nil)
            (def result (graph:analyze key))
            (put analysis-cache key result)
            (populate-file result key)
            result)))))

(defn invalidate-cache [path]
  "Remove a path from the analysis cache so it is re-analyzed on next access."
  (put analysis-cache (file-key path) nil))

; ── Eval handle table ───────────────────────────────────────────────────

(def eval-handles @{})

(defn handle-put [value]
  "Store a value in the handle table, return its UUID."
  (let [id (uuid-lib:v4)]
    (put eval-handles id {:value value})
    id))

(defn handle-get [id]
  "Retrieve a value by handle. Errors if the handle is unknown."
  (let [entry (get eval-handles id)]
    (when (nil? entry)
      (error {:error :unknown-handle :message (string "unknown handle: " id)}))
    (get entry :value)))

(defn value-kind [val is-error]
  "Kind string for a value. Reports :error when the eval failed."
  (if is-error ":error" (string ":" (type-of val))))

(defn value-shape [val]
  "Cheap shape hint: count for collections, keys_sample for structs."
  (case (type-of val)
    :array   {:count (length val)}
    :@array  {:count (length val)}
    :list    {:count (length val)}
    :struct  (let [ks (keys val)]
               {:count (length ks)
                :keys_sample (freeze (take 5 ks))})
    :@struct (let [ks (keys val)]
               {:count (length ks)
                :keys_sample (freeze (take 5 ks))})
    :string  {:bytes (length val)}
    :@string {:bytes (length val)}
    :set     {:count (length val)}
    :@set    {:count (length val)}
    nil))

; ── Signal diff (for watch notifications) ────────────────────────────────

(defn snapshot-signals [analysis]
  "Build a map of function-name -> signal struct for diff comparison."
  (def result @{})
  (each sym in (compile/symbols analysis)
    (when (= (get sym :kind) :function)
      (let [name (get sym :name)]
        (when-ok [sig (compile/signal analysis (keyword name))]
          (put result name sig)))))
  result)

(defn diff-signals [old-sigs new-sigs]
  "Compare two signal snapshots, return {:added :removed :changed}."
  (def added @[])
  (def removed @[])
  (def changed @[])
  (each name in (keys new-sigs)
    (def old-sig (get old-sigs name))
    (def new-sig (get new-sigs name))
    (if (nil? old-sig)
      (push added name)
      (unless (= old-sig new-sig)
        (push changed {:name name :before old-sig :after new-sig}))))
  (each name in (keys old-sigs)
    (when (nil? (get new-sigs name))
      (push removed name)))
  {:added (freeze added) :removed (freeze removed) :changed (freeze changed)})

(defn build-notification [path diff]
  "Build a model/updated JSON-RPC notification."
  (def changes @[])
  (each c in (get diff :changed)
    (def before (get c :before))
    (def after (get c :after))
    (each field in [:silent :io :yields :bits]
      (when (not (= (get before field) (get after field)))
        (push changes {:name (get c :name) :field (string field)
                       :before (get before field) :after (get after field)}))))
  {:jsonrpc "2.0"
   :method "notifications/model/updated"
   :params {:file path
            :functions_added (get diff :added)
            :functions_removed (get diff :removed)
            :signal_changes (freeze changes)}})

; ── Rebind stdio after imports ───────────────────────────────────────────

(parameterize ((*stdin* saved-stdin) (*stdout* saved-stdout) (*stderr* saved-stderr))

; ── JSON-RPC helpers ─────────────────────────────────────────────────────

(defn jsonrpc-result [id result]
  {:jsonrpc "2.0" :id id :result result})

(defn jsonrpc-error [id code message]
  {:jsonrpc "2.0" :id id :error {:code code :message message}})

(defn text-content [text]
  [{:type "text" :text text}])

(defn error-content [text]
  [{:type "text" :text text :isError true}])

(defn write-message [port msg]
  "Write MSG to PORT as one JSON line. One port/write carries the line and
   its newline, and writes to one port go out one at a time, so lines that
   several fibers write never interleave."
  (port/write port (string (json/serialize msg) "\n"))
  (port/flush port))

(defn send-response [response]
  "Answer the connection this fiber serves."
  (write-message (*stdout*) response))

(def err-msg graph:message-of)

; ── Connections and notifications ────────────────────────────────────────
; A notification has no caller, so it goes to every open connection, not
; to *stdout*: the fibers that send one run outside every connection.
; Stdio mode holds one connection, the process's stdout.

(def connections @[])

; The populated notification once population has ended, nil before. A
; connection that opens later gets it at once. Neither setting it and
; reading the connections, nor adding a connection and reading it, yields
; in between, so each connection gets it exactly once.
(def @populated nil)

(defn notify [port msg]
  "Send notification MSG to PORT. A failed write is logged; the
   connection's read loop ends it."
  (let [[ok? err] (protect (write-message port msg))]
    (unless ok?
      (eprintln "notification lost: " (err-msg err)))))

(defn notify-all [msg]
  "Send notification MSG to every open connection."
  (each port in (freeze connections)
    (notify port msg)))

(defn open-connection [port]
  "Add the output PORT of a new connection, and send it populated when
   population has already ended."
  (push connections port)
  (when populated
    (notify port populated)))

(defn close-connection [port]
  "Drop the output PORT of a connection whose read loop has ended."
  (let [i (find-index (fn [p] (= p port)) connections)]
    (when i (remove connections i))))

; ── Tool definitions ─────────────────────────────────────────────────────

(def tool-ping
  {:name "ping"
   :description "Return pong. Use to verify the server is alive."
   :inputSchema {:type "object" :properties {} :required []}})

(def tool-sparql-query
  {:name "sparql_query"
   :description "Execute a SPARQL query (SELECT, ASK, or CONSTRUCT) against the RDF knowledge graph."
   :inputSchema {:type "object"
                 :properties {:query {:type "string"
                                      :description "SPARQL query string"}}
                 :required ["query"]}})

(def tool-sparql-update
  {:name "sparql_update"
   :description "Execute a SPARQL UPDATE operation against the RDF knowledge graph."
   :inputSchema {:type "object"
                 :properties {:update {:type "string"
                                       :description "SPARQL Update string"}}
                 :required ["update"]}})

(def tool-load-rdf
  {:name "load_rdf"
   :description "Load RDF data from a string into the knowledge graph. Formats: turtle, ntriples, nquads, rdfxml."
   :inputSchema {:type "object"
                 :properties {:data   {:type "string" :description "RDF data as a string"}
                              :format {:type "string"
                                       :enum ["turtle" "ntriples" "nquads" "rdfxml"]
                                       :description "RDF serialization format"}}
                 :required ["data" "format"]}})

(def tool-dump-rdf
  {:name "dump_rdf"
   :description "Serialize the RDF knowledge graph to a string."
   :inputSchema {:type "object"
                 :properties {:format {:type "string"
                                       :enum ["turtle" "ntriples" "nquads" "rdfxml"]
                                       :description "RDF serialization format (default: turtle)"}}
                 :required []}})

(def tool-analyze-file
  {:name "analyze_file"
   :description "Analyze an Elle source file. Returns a summary of symbols, signals, diagnostics, and observations. Populates the RDF graph."
   :inputSchema {:type "object"
                 :properties {:path {:type "string" :description "Path to the .lisp file"}}
                 :required ["path"]}})

(def tool-portrait
  {:name "portrait"
   :description "Semantic portrait of a function or module. Shows effect profile, failure modes, composition properties, and observations."
   :inputSchema {:type "object"
                 :properties {:path     {:type "string" :description "Path to the .lisp file"}
                              :function {:type "string" :description "Function name (omit for module portrait)"}}
                 :required ["path"]}})

(def tool-signal-query
  {:name "signal_query"
   :description "Find the functions that match a signal query: silent, yields, or a signal keyword such as io or error."
   :inputSchema {:type "object"
                 :properties {:path  {:type "string" :description "Path to the .lisp file"}
                              :query {:type "string" :description "Signal property to match"}}
                 :required ["path" "query"]}})

(def tool-impact
  {:name "impact"
   :description "Assess the impact of changing a function. Shows its signal, its callers with a warning where a caller is silent, its callees, and the captures its source names."
   :inputSchema {:type "object"
                 :properties {:path     {:type "string" :description "Path to the .lisp file"}
                              :function {:type "string" :description "Function name to assess"}}
                 :required ["path" "function"]}})

(def tool-verify-invariants
  {:name "verify_invariants"
   :description "Check project invariants encoded as SPARQL ASK queries."
   :inputSchema {:type "object"
                 :properties {:path {:type "string"
                                     :description "Path to invariants file (default: .elle-invariants.lisp)"}}
                 :required []}})

(def tool-compile-rename
  {:name "compile_rename"
   :description "Binding-aware rename of a function or variable and all its references."
   :inputSchema {:type "object"
                 :properties {:path     {:type "string" :description "Path to Elle source file"}
                              :old_name {:type "string" :description "Current name"}
                              :new_name {:type "string" :description "New name"}}
                 :required ["path" "old_name" "new_name"]}})

(def tool-compile-extract
  {:name "compile_extract"
   :description "Extract a line range into a new function. Computes free variables and signal."
   :inputSchema {:type "object"
                 :properties {:path       {:type "string"  :description "Path to Elle source file"}
                              :from       {:type "string"  :description "Function to extract from"}
                              :start_line {:type "integer" :description "Start line (1-indexed)"}
                              :end_line   {:type "integer" :description "End line (1-indexed)"}
                              :name       {:type "string"  :description "Name for extracted function"}}
                 :required ["path" "from" "start_line" "end_line" "name"]}})

(def tool-compile-parallelize
  {:name "compile_parallelize"
   :description "Check if functions can safely run in parallel. Verifies no shared mutable captures."
   :inputSchema {:type "object"
                 :properties {:path      {:type "string" :description "Path to Elle source file"}
                              :functions {:type "array" :items {:type "string"}
                                          :description "Function names to check"}}
                 :required ["path" "functions"]}})

(def tool-trace
  {:name "trace"
   :description "Trace an Elle function through primitives into Rust implementation. Shows the full call chain: Elle code -> Elle primitives -> Rust functions -> deeper Rust calls."
   :inputSchema {:type "object"
                 :properties {:path     {:type "string" :description "Path to the .lisp file"}
                              :function {:type "string" :description "Function name to trace"}
                              :depth    {:type "integer" :description "Max Rust call depth (default: 2)"}}
                 :required ["path" "function"]}})

(def tool-eval
  {:name "eval"
   :description "Evaluate an Elle lambda against the persistent image. Returns a handle (UUID) naming the result — large values stay in the image. Compose by passing prior handles as inputs. stdout/stderr are captured and returned."
   :inputSchema {:type "object"
                 :properties {:lambda     {:type "string"
                                           :description "Elle source for a callable expression, e.g. \"(fn [prev] (take 10 prev))\""}
                              :inputs     {:type "array"
                                           :items {:type "string"}
                                           :description "Handles from prior eval calls, passed positionally as arguments"}
                              :timeout_ms {:type "integer"
                                           :description "Wall-clock timeout in milliseconds (default: 10000; 0 to disable)"}}
                 :required ["lambda"]}})

; ── SPARQL tool handlers ─────────────────────────────────────────────────

(defn call-sparql-query [arguments]
  (let [query (get arguments "query")]
    (when (nil? query)
      (error {:error :invalid-params :message "missing required parameter: query"}))
    ; No timeout: ox:query is one FFI call that never yields, so a timer
    ; fiber could not run until the query had ended anyway.
    (let [[ok? result] (protect (ox:query store query))]
      (if (not ok?)
        (error-content (string/format "SPARQL error: {}" (err-msg result)))
        (text-content (cond
                         (boolean? result) (if result "true" "false")
                         (array? result)   (if (empty? result) "No results." (json/pretty result))
                         true              (string result)))))))

(defn call-sparql-update [arguments]
  (let [update-str (get arguments "update")]
    (when (nil? update-str)
      (error {:error :invalid-params :message "missing required parameter: update"}))
    (let [[ok? result] (protect (ox:update store update-str))]
      (if ok?
        (begin (flush-store) (text-content "Update executed successfully."))
        (error-content (string/format "SPARQL update error: {}" (err-msg result)))))))

(defn call-load-rdf [arguments]
  (let [data (get arguments "data")
        fmt  (get arguments "format")]
    (when (nil? data)
      (error {:error :invalid-params :message "missing required parameter: data"}))
    (when (nil? fmt)
      (error {:error :invalid-params :message "missing required parameter: format"}))
    (let [[ok? result] (protect (ox:load store data (keyword fmt)))]
      (if ok?
        (begin (flush-store) (text-content "RDF data loaded successfully."))
        (error-content (string/format "Load error: {}" (err-msg result)))))))

(defn call-dump-rdf [arguments]
  (let* [fmt (or (get arguments "format") "turtle")
         [ok? result] (protect (ox:dump store (keyword fmt)))]
    (if ok?
      (text-content result)
      (error-content (string/format "Dump error: {}" (err-msg result))))))

; ── Semantic tool handlers ───────────────────────────────────────────────

(defn call-analyze-file [arguments]
  (def path (get arguments "path"))
  (when (nil? path)
    (error {:error :invalid-params :message "missing required parameter: path"}))

  (def analysis (get-or-analyze path))
  (def diags (compile/diagnostics analysis))
  (def fn-names (map (fn [s] (get s :name))
                     (filter (fn [s] (= (get s :kind) :function))
                             (compile/symbols analysis))))

  ; Each function lands in the first bucket whose test its signal passes.
  (def buckets [["Silent" (fn [sig] (get sig :silent))]
                ["Delegating" (fn [sig] (not (empty? (get sig :propagates))))]
                ["I/O" (fn [sig] (get sig :io))]
                ["Yielding" (fn [sig] (get sig :yields))]
                ["Other" (fn [sig] true)]])
  (def members (map (fn [_] @[]) buckets))
  (def observations @[])

  (each name in fn-names
    (when-ok [sig (compile/signal analysis (keyword name))]
      (push (get members (find-index (fn [b] ((get b 1) sig)) buckets)) name)
      (when-ok [caps (portrait-lib:captures analysis (keyword name))]
        (when-ok [callees (compile/callees analysis (keyword name))]
          (each o in (portrait-lib:observations analysis name sig caps callees)
            (push observations
              (string/format "{}: [{}] {}" name (get o :kind) (get o :message))))))))

  (def out @"")
  (push out (string/format "Analyzed {} (graph populated)\n\n" path))
  (push out (string/format "Functions: {}\n\n" (length fn-names)))
  (each i in (range (length buckets))
    (let [names (get members i)]
      (unless (empty? names)
        (push out (string/format "  {} ({}): {}\n"
          (get (get buckets i) 0) (length names) (string/join names ", "))))))

  (when (not (empty? diags))
    (push out "\nDiagnostics:\n")
    (each d in diags
      (push out (string/format "  [{}] {} (line {})\n"
        (get d :severity) (get d :message) (or (get d :line) "?")))))

  (when (not (empty? observations))
    (push out "\nObservations:\n")
    (each o in observations
      (push out (string/format "  - {}\n" o))))

  (text-content (freeze out)))

(defn call-portrait [arguments]
  (def path (get arguments "path"))
  (when (nil? path)
    (error {:error :invalid-params :message "missing required parameter: path"}))
  (def analysis (get-or-analyze path))
  (def fn-name (get arguments "function"))
  (if (nil? fn-name)
    (text-content (portrait-lib:render-module (portrait-lib:module analysis)))
    (text-content (portrait-lib:render (portrait-lib:function analysis (keyword fn-name))))))

(defn call-signal-query [arguments]
  (def path (get arguments "path"))
  (def query (get arguments "query"))
  (when (nil? path)
    (error {:error :invalid-params :message "missing required parameter: path"}))
  (when (nil? query)
    (error {:error :invalid-params :message "missing required parameter: query"}))
  (def analysis (get-or-analyze path))
  (def matches (compile/query-signal analysis (keyword query)))
  (def out @"")
  (push out (string/format "Functions matching '{}' in {}:\n\n" query path))
  (if (empty? matches)
    (push out "  (none)\n")
    (each m in matches
      (push out (string/format "  {} (line {})\n"
        (get m :name) (or (get m :line) "?")))))
  (text-content (freeze out)))

(defn call-impact [arguments]
  (def path (get arguments "path"))
  (def fn-name (get arguments "function"))
  (when (nil? path)
    (error {:error :invalid-params :message "missing required parameter: path"}))
  (when (nil? fn-name)
    (error {:error :invalid-params :message "missing required parameter: function"}))
  (def analysis (get-or-analyze path))
  (def sig (compile/signal analysis (keyword fn-name)))
  (def callers (compile/callers analysis (keyword fn-name)))
  (def callees (compile/callees analysis (keyword fn-name)))

  (def out @"")
  (push out (string/format "Impact analysis for '{}' in {}\n\n" fn-name path))
  (push out (string/format "Current signal: {}\n" sig))
  (push out (string/format "  silent={} yields={} io={}\n\n"
    (get sig :silent) (get sig :yields) (get sig :io)))

  (push out (string/format "Called by ({} callers):\n" (length callers)))
  (each c in callers
    (def caller-name (get c :name))
    (push out (string/format "  {} (line {}, tail={})"
      caller-name (or (get c :line) "?") (or (get c :tail) false)))
    (when-ok [caller-sig (compile/signal analysis (keyword caller-name))]
      (when (get caller-sig :silent)
        (push out " ! caller is silent — adding effects here will propagate")))
    (push out "\n"))

  (push out (string/format "\nCalls ({} callees):\n" (length callees)))
  (each c in callees
    (push out (string/format "  {} (line {}, tail={})\n"
      (get c :name) (or (get c :line) "?") (or (get c :tail) false))))

  (def caps (portrait-lib:captures analysis (keyword fn-name)))
  (when (not (empty? caps))
    (push out "\nCaptures:\n")
    (each cap in caps
      (push out (string/format "  {} ({}{})\n"
        (get cap :name) (get cap :kind)
        (if (get cap :mutated) ", mutable" "")))))

  (text-content (freeze out)))

(defn call-verify-invariants [arguments]
  (def inv-path (or (get arguments "path") ".elle-invariants.lisp"))
  (def @src nil)
  (let [[ok? result] (protect (file/read inv-path))]
    (if ok?
      (assign src result)
      (error {:error :io-error
              :message (string/format "cannot read invariants file: {}" inv-path)})))
  (def @invariants nil)
  (let [[ok? result] (protect (eval (read src)))]
    (if ok?
      (assign invariants result)
      (error {:error :parse-error
              :message (string/format "cannot parse invariants: {}" (err-msg result))})))

  (def out @"")
  (def @pass-count 0)
  (def @fail-count 0)
  (each inv in invariants
    (def name (get inv :name))
    (def query (get inv :query))
    (def expected (get inv :expect))
    (def @actual nil)
    (let [[ok? result] (protect (ox:query store query))]
      (if ok?
        (assign actual result)
        (begin
          (push out (string/format "  x {} — query error: {}\n" name (err-msg result)))
          (assign fail-count (+ fail-count 1)))))
    (when (not (nil? actual))
      (if (= actual expected)
        (begin
          (push out (string/format "  ok {}\n" name))
          (assign pass-count (+ pass-count 1)))
        (begin
          (push out (string/format "  x {} — expected {}, got {}\n" name expected actual))
          (assign fail-count (+ fail-count 1))))))
  (text-content (string (string/format "Invariant check: {} passed, {} failed\n\n"
    pass-count fail-count) (freeze out))))

; ── Transformation tool handlers ─────────────────────────────────────────

(defn call-compile-rename [arguments]
  (def path (get arguments "path"))
  (def old-name (get arguments "old_name"))
  (def new-name (get arguments "new_name"))
  (def analysis (get-or-analyze path))
  (text-content (json/serialize
    (compile/rename analysis (keyword old-name) (keyword new-name)))))

(defn call-compile-extract [arguments]
  (def path (get arguments "path"))
  (def analysis (get-or-analyze path))
  (text-content (json/serialize
    (compile/extract analysis
      {:from  (keyword (get arguments "from"))
       :lines [(get arguments "start_line") (get arguments "end_line")]
       :name  (keyword (get arguments "name"))}))))

(defn call-compile-parallelize [arguments]
  (def path (get arguments "path"))
  (def analysis (get-or-analyze path))
  (text-content (json/serialize
    (compile/parallelize analysis (map keyword (get arguments "functions"))))))

; ── Trace tool handler ────────────────────────────────────────────────────

(defn rdf-val [term]
  "Extract the value from an RDF term like [\"literal\" \"x\"] or [\"iri\" \"x\"]."
  (get term 1))

(defn query-rust-callees [rust-fn depth max-depth]
  "Recursively query Rust call edges, return a tree of {:name :file :line :iri :calls}."
  (if (>= depth max-depth) []
    (block
      (def rows (ox:query store
        (string/format "SELECT ?callee ?file ?line ?target WHERE {{
           <{}> <urn:rust:calls> ?target .
           ?target <urn:rust:name> ?callee .
           OPTIONAL {{ ?target <urn:rust:file> ?file }}
           OPTIONAL {{ ?target <urn:rust:line> ?line }}
         }}" rust-fn)))
      (def result @[])
      (each row in rows
        (def callee-name (rdf-val (get row :callee)))
        (def callee-file (when (get row :file) (rdf-val (get row :file))))
        (def callee-line (when (get row :line) (rdf-val (get row :line))))
        (def callee-iri (rdf-val (get row :target)))
        (def children (query-rust-callees callee-iri (+ depth 1) max-depth))
        (push result {:name callee-name :file callee-file :line callee-line
                      :iri callee-iri :calls children}))
      (freeze result))))

(defn format-rust-tree [nodes indent]
  "Render a Rust call tree as indented text with file:line and IRI."
  (def out @"")
  (each node in nodes
    (push out (string/format "{}[rust] {}" indent (get node :name)))
    (when (get node :file)
      (push out (string/format " {}:{}" (get node :file) (or (get node :line) "?"))))
    (push out (string/format "  <{}>\n" (get node :iri)))
    (push out (format-rust-tree (get node :calls) (string indent "  "))))
  (freeze out))

(defn call-trace [arguments]
  (unless graph:rust?
    (error {:error :unavailable
            :message "trace requires the syn plugin (plugin/syn not found)"}))
  (def path (get arguments "path"))
  (def fn-name (get arguments "function"))
  (def max-depth (or (get arguments "depth") 2))
  (when (nil? path)
    (error {:error :invalid-params :message "missing required parameter: path"}))
  (when (nil? fn-name)
    (error {:error :invalid-params :message "missing required parameter: function"}))

  (def analysis (get-or-analyze path))
  (def callees (compile/callees analysis (keyword fn-name)))

  (def out @"")
  (push out (string/format "Trace: {} in {}\n\n" fn-name path))

  (each callee in callees
    (def callee-name (get callee :name))
    (def callee-line (or (get callee :line) "?"))
    (def callee-tail (or (get callee :tail) false))

    ; Check if this callee is a primitive with a Rust implementation
    (def impl-rows (ox:query store
      (string/format "SELECT ?impl ?file ?line WHERE {{
         <urn:elle:fn:{}> <urn:elle:implemented-by> ?impl .
         OPTIONAL {{ ?impl <urn:rust:file> ?file }}
         OPTIONAL {{ ?impl <urn:rust:line> ?line }}
       }}" (graph:encode-name callee-name))))

    (def elle-fn-iri (string/format "urn:elle:fn:{}" (graph:encode-name callee-name)))
    (push out (string/format "  [elle] {} (line {}, tail={})  <{}>\n"
      callee-name callee-line callee-tail elle-fn-iri))

    (if (empty? impl-rows)
      ; Not a primitive — it's an Elle-defined function, show its signal
      (when-ok [sig (compile/signal analysis (keyword callee-name))]
        (push out (string/format "         signal: {}\n"
          (if (get sig :silent) "silent"
            (string/join (sort (map string (->array (get sig :bits)))) ", ")))))

      ; Primitive — trace into Rust
      (each impl-row in impl-rows
        (def impl-iri (rdf-val (get impl-row :impl)))
        (def rust-file (when (get impl-row :file) (rdf-val (get impl-row :file))))
        (def rust-line (when (get impl-row :line) (rdf-val (get impl-row :line))))

        ; Extract the Rust function name from the IRI
        (def rust-name-rows (ox:query store
          (string/format "SELECT ?name WHERE {{ <{}> <urn:rust:name> ?name }}" impl-iri)))
        (def rust-name (if (empty? rust-name-rows)
                         impl-iri
                         (rdf-val (get (first rust-name-rows) :name))))

        (push out (string/format "    -> [rust] {}" rust-name))
        (when rust-file
          (push out (string/format " {}:{}" rust-file (or rust-line "?"))))
        (push out (string/format "  <{}>\n" impl-iri))

        ; Trace deeper into Rust calls
        (def children (query-rust-callees impl-iri 0 max-depth))
        (push out (format-rust-tree children "         ")))))

  (text-content (freeze out)))

; ── Eval tool handler ──────────────────────────────────────────────────

(defn call-eval [arguments]
  (let* [lambda-src (get arguments "lambda")
         input-ids  (or (get arguments "inputs") [])
         timeout-ms (or (get arguments "timeout_ms") 10000)]

    (when (nil? lambda-src)
      (error {:error :invalid-params :message "missing required parameter: lambda"}))

    ; Parse the lambda source
    (def @parsed nil)
    (let [[ok? val] (protect (read lambda-src))]
      (if ok? (assign parsed val)
        (error {:error :parse-error
                :message (string "cannot parse lambda: " (err-msg val))})))

    ; Eval to get a callable value
    (def @callable nil)
    (let [[ok? val] (protect (eval parsed))]
      (if ok? (assign callable val)
        (error {:error :eval-error
                :message (string "lambda eval failed: " (err-msg val))})))

    (when (not (callable? callable))
      (error {:error :type-error
              :message (string "lambda must evaluate to a callable, got "
                         (type-of callable))}))

    ; Resolve input handles
    (def input-vals @[])
    (each id in input-ids
      (push input-vals (handle-get id)))

    ; Arity check for closures
    (when (= (type-of callable) :closure)
      (let [a (arity callable)
            n (length input-ids)]
        (cond
          (nil? a)     nil
          (integer? a) (unless (= a n)
                          (error {:error :arity-mismatch
                                  :message (string "lambda expects " a " args, got " n)}))
          true         (unless (>= n (first a))
                          (error {:error :arity-mismatch
                                  :message (string "lambda expects at least "
                                             (first a) " args, got " n)})))))

    ; Capture the lambda's output in files under a fresh temp directory,
    ; which with-temp-dir deletes when the call ends.
    (with-temp-dir scratch
      (let* [out-path (path/join scratch "out")
             err-path (path/join scratch "err")
             out-port (port/open out-path :write)
             err-port (port/open err-path :write)]
        (begin
          ; Execute with I/O capture and optional timeout
          (let* [input-list (freeze input-vals)
                 thunk (fn []
                          (parameterize ((*stdout* out-port) (*stderr* err-port))
                            (apply callable input-list)))
                 start (clock/monotonic)
                 [ok? result] (let [[p-ok? p-val] (if (and timeout-ms (> timeout-ms 0))
                                                      (protect (ev/timeout (/ timeout-ms 1000) thunk))
                                                      (protect (thunk)))]
                                 (if (and p-ok? (nil? p-val) timeout-ms (> timeout-ms 0))
                                   [false {:error :timeout :message "operation timed out"}]
                                   [p-ok? p-val]))
                 duration-ns (int (* (- (clock/monotonic) start) 1000000000))]

            ; Flush and close captured I/O ports
            (protect (port/flush out-port))
            (protect (port/flush err-port))
            (protect (port/close out-port))
            (protect (port/close err-port))

            ; Read captured output
            (def @stdout-text "")
            (def @stderr-text "")
            (let [[rd-ok? rd-val] (protect (file/read out-path))]
              (when rd-ok? (assign stdout-text rd-val)))
            (let [[rd-ok? rd-val] (protect (file/read err-path))]
              (when rd-ok? (assign stderr-text rd-val)))

            ; Build response
            (let* [handle (handle-put result)
                   kind (value-kind result (not ok?))
                   shape (if ok?
                            (value-shape result)
                            {:reason (get result :error)
                             :message (err-msg result)})]
              (text-content (json/serialize
                {:ok ok?
                 :handle handle
                 :kind kind
                 :shape shape
                 :stdout stdout-text
                 :stderr stderr-text
                 :duration_ns duration-ns
                 :fibers []})))))))))

; ── Test orchestration ───────────────────────────────────────────────────

(def tool-test-run
  {:name "test_run"
   :description "Run tests and record the result under the HEAD commit and the mode. smoke and test run that make target on the release build; single runs one file. Answers pass or fail, the failure lines, the duration, and whether the worktree was clean."
   :inputSchema {:type "object"
                 :properties {:mode {:type "string" :enum ["smoke" "test" "single"]
                                     :description "smoke or test runs that make target; single runs the file at path"}
                              :path {:type "string" :description "The file to run, for single"}
                              :elle {:type "string"
                                     :description "The elle binary, for single (default: ./target/release/elle)"}
                              :jit {:type "string" :enum ["off" "eager" "adaptive"]
                                    :description "The JIT policy, for single: off, eager (--jit=0), or adaptive (the default policy)"}}
                 :required ["mode"]}})

(def tool-test-status
  {:name "test_status"
   :description "The recorded test results for a commit, one per mode: passed, clean, duration, failed_count, timestamp."
   :inputSchema {:type "object"
                 :properties {:sha {:type "string" :description "Git SHA (default: HEAD)"}
                              :mode {:type "string" :description "Only this mode: smoke, test or single (default: every mode)"}}
                 :required []}})

(def tool-test-history
  {:name "test_history"
   :description "Recorded test results across commits, newest first."
   :inputSchema {:type "object"
                 :properties {:limit {:type "integer" :description "How many records (default: 10)"}}
                 :required []}})

(def tool-test-gate
  {:name "test_gate"
   :description "Whether a commit is clear to push: a passing test run recorded for it on a clean worktree."
   :inputSchema {:type "object"
                 :properties {:sha {:type "string" :description "Git SHA (default: HEAD)"}}
                 :required []}})

(def tool-push-ready
  {:name "push_ready"
   :description "Push HEAD after test_gate passes for it; refuse with the reason otherwise."
   :inputSchema {:type "object"
                 :properties {:remote {:type "string" :description "Remote name (default: origin)"}
                              :branch {:type "string" :description "Branch name"}}
                 :required ["branch"]}})

(def tool-push-wip
  {:name "push_wip"
   :description "Push without test gate. For saving work or requesting review."
   :inputSchema {:type "object"
                 :properties {:remote {:type "string" :description "Remote name (default: origin)"}
                              :branch {:type "string" :description "Branch name"}}
                 :required ["branch"]}})

; ── Aggregate all tools ──────────────────────────────────────────────────
;
; Must come after every (def tool-* ...) form: the surrounding
; (parameterize ...) body is analyzed sequentially, not as a letrec,
; so forward references to tools defined later would fail with
; "undefined variable: tool-..." (surfacing as a poison node at the
; array-literal expansion site).

(def all-tools
  [tool-ping tool-sparql-query tool-sparql-update tool-load-rdf tool-dump-rdf
   tool-analyze-file tool-portrait tool-signal-query tool-impact
   tool-verify-invariants tool-compile-rename tool-compile-extract
   tool-compile-parallelize tool-trace tool-eval
   tool-test-run tool-test-status tool-test-history tool-test-gate
   tool-push-ready tool-push-wip])

; ── Test orchestration handlers ──────────────────────────────────────────

(defn invalid [message]
  "Refuse a tool call whose arguments are wrong."
  (error {:error :invalid-params :message message}))

(defn run [program args]
  "Run PROGRAM with ARGS to completion. Answers {:exit :stdout :stderr
   :duration}, the duration in seconds."
  (let [start (clock/monotonic)
        r (subprocess/system program args)]
    (put r :duration (- (clock/monotonic) start))))

(defn git [& args]
  "The trimmed standard output of git ARGS. A git that fails is an error."
  (let [r (subprocess/system "git" args)]
    (unless (= (get r :exit) 0)
      (error {:error :git
              :message (string "git " (string/join args " ") ": "
                               (string/trim (get r :stderr)))}))
    (string/trim (get r :stdout))))

(defn git-sha []
  "The HEAD commit."
  (git "rev-parse" "HEAD"))

(defn git-clean? []
  "Whether the worktree has no change."
  (empty? (git "status" "--porcelain")))

(def release-elle "./target/release/elle")

(def make-release-args
  ["ELLE=./target/release/elle" "ELLE_RIG=./target/release/elle-rig"
   "CARGO_PROFILE=--release"])

(def jit-flags {"off" ["--jit=off"] "eager" ["--jit=0"] "adaptive" []})

(defn test-command [arguments]
  "The [program args] that test_run ARGUMENTS ask for. Refuses an argument
   its mode does not take."
  (let [mode (get arguments "mode")
        path (get arguments "path")
        elle (get arguments "elle")
        jit (get arguments "jit")]
    (cond
      (= mode "single")
        (let [flags (if (nil? jit) [] (get jit-flags jit))]
          (when (nil? path) (invalid "single mode needs path"))
          (when (nil? flags) (invalid (string "unknown jit policy: " jit)))
          [(or elle release-elle) [...flags path]])
      (or (= mode "smoke") (= mode "test"))
        (begin
          (unless (and (nil? elle) (nil? jit))
            (invalid "elle and jit apply to single mode alone"))
          ["make" [mode ...make-release-args]])
      true
        (invalid (string "unknown mode: " mode)))))

(defn parse-test-failures [stderr]
  "The failure lines of a test run's stderr: each line that holds ✗."
  (freeze (map (fn [line] {:message (string/trim line)})
               (filter (fn [line] (string/contains? line "✗"))
                       (string/split stderr "\n")))))

(defn turtle-escape [s]
  "Escape a string for embedding in a Turtle literal."
  (-> s
      (string/replace "\\" "\\\\")
      (string/replace "\"" "\\\"")
      (string/replace "\n" "\\n")
      (string/replace "\r" "\\r")))

(defn store-test-result [sha mode clean passed duration failures stderr]
  "Store test result as RDF triples, including truncated stderr."
  (let* [iri (string/format "urn:test:{}:{}" sha mode)
         trunc-stderr (if (> (length stderr) 10000)
                         (string (slice stderr 0 10000) "\n...[truncated]")
                         stderr)
         ttl (string/format
               "<{}> a <urn:elle:TestRun> ;
                   <urn:elle:sha> \"{}\" ;
                   <urn:elle:mode> \"{}\" ;
                   <urn:elle:clean> {} ;
                   <urn:elle:passed> {} ;
                   <urn:elle:duration> \"{}\" ;
                   <urn:elle:timestamp> \"{}\" ;
                   <urn:elle:failed-count> {} ;
                   <urn:elle:stderr> \"{}\" ."
               iri sha mode
               (if clean "true" "false")
               (if passed "true" "false")
               duration (clock/realtime)
               (length failures)
               (turtle-escape trunc-stderr))]
    ; Delete old result for this sha+mode, then insert new.
    ; Both are FFI calls (no yield), so the gap is crash-only.
    (ox:update store (string/format "DELETE WHERE {{ <{}> ?p ?o . }}" iri))
    (ox:load store ttl :turtle)
    (flush-store)))

(defn term-text [term]
  "The text of an RDF term, as a query row holds it."
  (get term 1))

(defn test-records [where limit]
  "The stored test runs that the SPARQL pattern WHERE also matches, newest
   first, at most LIMIT of them, each as plain values."
  (map (fn [row]
         {:sha (term-text (get row :sha))
          :mode (term-text (get row :mode))
          :passed (= (term-text (get row :passed)) "true")
          :clean (= (term-text (get row :clean)) "true")
          :duration (parse-float (term-text (get row :duration)))
          :failed_count (parse-int (term-text (get row :failed_count)))
          :timestamp (parse-float (term-text (get row :timestamp)))})
       (ox:query store
         (string/format
           "SELECT ?sha ?mode ?passed ?clean ?duration ?failed_count ?timestamp
            WHERE {{
              ?run a <urn:elle:TestRun> ;
                   <urn:elle:sha> ?sha ;
                   <urn:elle:mode> ?mode ;
                   <urn:elle:passed> ?passed ;
                   <urn:elle:clean> ?clean ;
                   <urn:elle:duration> ?duration ;
                   <urn:elle:failed-count> ?failed_count ;
                   <urn:elle:timestamp> ?timestamp .
              {}
            }}
            ORDER BY DESC(?timestamp)
            LIMIT {}" where limit))))

(defn literal-is [variable text]
  "A SPARQL filter that VARIABLE equals the string TEXT."
  (string/format "FILTER(?{} = \"{}\")" variable (turtle-escape text)))

(defn call-test-run [arguments]
  (let* [[program args] (test-command arguments)
         mode (get arguments "mode")
         sha (git-sha)
         clean (git-clean?)
         result (run program args)
         passed (= (get result :exit) 0)
         failures (if passed [] (parse-test-failures (get result :stderr)))]
    (store-test-result sha mode clean passed (get result :duration) failures
                       (get result :stderr))
    (text-content (json/pretty
      {:passed passed
       :failed-count (length failures)
       :failures failures
       :duration (get result :duration)
       :clean clean
       :sha sha}))))

(defn call-test-status [arguments]
  (let* [sha (or (get arguments "sha") (git-sha))
         mode (get arguments "mode")
         records (test-records (string (literal-is "sha" sha)
                                       (if mode (literal-is "mode" mode) ""))
                               100)]
    (text-content (json/pretty
      {:sha sha
       :results (if (empty? records) "no test records found" records)}))))

(defn call-test-history [arguments]
  (text-content (json/pretty (test-records "" (or (get arguments "limit") 10)))))

(defn gate-refusal [sha]
  "Why SHA may not be pushed, or nil when it may."
  (let [records (test-records (string (literal-is "sha" sha) (literal-is "mode" "test")) 1)
        record (get records 0)]
    (cond
      (nil? record)               "no test record for this SHA"
      (not (get record :passed))  "tests failed"
      (not (get record :clean))   "worktree was dirty when tests ran"
      true                        nil)))

(defn call-test-gate [arguments]
  (let* [sha (or (get arguments "sha") (git-sha))
         refusal (gate-refusal sha)]
    (text-content (json/pretty (if refusal
                                 {:ready false :reason refusal}
                                 {:ready true :sha sha})))))

(defn call-push [arguments gated]
  (let* [remote (or (get arguments "remote") "origin")
         branch (get arguments "branch")]
    (when (nil? branch)
      (invalid "missing required parameter: branch"))
    (when gated
      (let [refusal (gate-refusal (git-sha))]
        (when refusal
          (error {:error :test-gate-failed
                  :message (string "push blocked: " refusal)}))))
    (let [r (subprocess/system "git" ["push" remote branch])]
      (if (= (get r :exit) 0)
        (text-content (string/format "pushed {} to {}/{}" (git-sha) remote branch))
        (error-content (string/format "push failed: {}" (get r :stderr)))))))

(defn call-push-ready [arguments]
  (call-push arguments true))

(defn call-push-wip [arguments]
  (call-push arguments false))

; ── Tool dispatch ────────────────────────────────────────────────────────

(defn dispatch-tool [name arguments]
  (case name
    "ping"                (text-content "pong")
    "sparql_query"        (call-sparql-query arguments)
    "sparql_update"       (call-sparql-update arguments)
    "load_rdf"            (call-load-rdf arguments)
    "dump_rdf"            (call-dump-rdf arguments)
    "analyze_file"        (call-analyze-file arguments)
    "portrait"            (call-portrait arguments)
    "signal_query"        (call-signal-query arguments)
    "impact"              (call-impact arguments)
    "verify_invariants"   (call-verify-invariants arguments)
    "compile_rename"      (call-compile-rename arguments)
    "compile_extract"     (call-compile-extract arguments)
    "compile_parallelize" (call-compile-parallelize arguments)
    "trace"               (call-trace arguments)
    "eval"                (call-eval arguments)
    "test_run"            (call-test-run arguments)
    "test_status"         (call-test-status arguments)
    "test_history"        (call-test-history arguments)
    "test_gate"           (call-test-gate arguments)
    "push_ready"          (call-push-ready arguments)
    "push_wip"            (call-push-wip arguments)
    (error {:error :method-not-found
            :message (string/format "unknown tool: {}" name)})))

; ── MCP method dispatch ─────────────────────────────────────────────────

(defn handle-initialize [id _params]
  (jsonrpc-result id
    {:protocolVersion "2025-03-26"
     :capabilities {:tools {:listChanged false}}
     :serverInfo {:name "elle-mcp" :version server-version}
     :instructions "Elle semantic analysis server with RDF knowledge graph and program transformation. Use tools/list to discover available tools."}))

(defn handle-tools-list [id _params]
  (jsonrpc-result id {:tools all-tools}))

(defn handle-tools-call [id params]
  (let [name (get params "name")
        arguments (or (get params "arguments") {})]
    (let [[ok? content] (protect (dispatch-tool name arguments))]
      (if ok?
        (jsonrpc-result id {:content content})
        (jsonrpc-result id {:content (error-content
                                       (string/format "Internal error: {}"
                                         (err-msg content)))
                            :isError true})))))

(defn handle-ping [id _params]
  (jsonrpc-result id {}))

(defn handle-request [msg]
  (let [method (get msg "method")
        id     (get msg "id")
        params (or (get msg "params") {})]
    (if (nil? id)
      nil
      (case method
        "initialize"  (handle-initialize id params)
        "ping"        (handle-ping id params)
        "tools/list"  (handle-tools-list id params)
        "tools/call"  (handle-tools-call id params)
        (jsonrpc-error id -32601 (string/format "method not found: {}" method))))))

; ── Main loop ────────────────────────────────────────────────────────────

;; Transport: stdio by default. With `--listen unix:///path` (or
;; `tcp://addr:port`) the server accepts connections on a socket, so several
;; clients can share ONE elle process. Each connection runs the same
;; line loop in its own fiber; `parameterize` rebinds *stdin*/*stdout* to the
;; connection's ports, and parameter frames are per-fiber, so a response
;; goes to the connection that asked. A notification goes to every open
;; connection through notify-all.
(defn parse-tcp-listen [spec]
  "Parse tcp://addr:port into a listen map."
  (let [rest (string/replace spec "tcp://" "")
        bits (string/split rest ":")]
    {:kind :tcp :addr (get bits 0) :port (parse-int (get bits 1))}))

(defn find-listen []
  "Parse --listen <spec> from argv. nil = stdio."
  (let [args (sys/args)]
    (def @out nil)
    (def @i 0)
    (while (< i (length args))
      (when (and (= (get args i) "--listen") (nil? out))
        (assign out (get args (+ i 1))))
      (assign i (+ i 1)))
    (when (not (nil? out))
      (cond
        (string/starts-with? out "unix://")
         {:kind :unix :path (string/replace out "unix://" "")}
        (string/starts-with? out "tcp://")
         (parse-tcp-listen out)
        true
         (error {:error :bad-listen :message out})))))

; FIXME: this parse stands in a function of its own only to dodge a
; use-after-free in Elle's region memory. When a protect over a call on a
; port/read-line result stands in the same body as a later ev/join, the
; join reads freed memory: `get` then reports "expected collection, got
; @array", and --trace=guardfree names UpdateCapture. Inlined into the loop
; below, the parse brings the server down at the first tool that joins a
; fiber. The smallest program that fails, fed one JSON line on stdin:
;   (let [line (port/read-line (*stdin*))]
;     (protect (json/parse line))
;     (println (ev/join (ev/spawn (fn [] 1)))))
; Inline the parse again once that program prints 1. Tracked in
; elle-lisp/elle#1505, which this program is a witness of.
(defn parse-request [line]
  "Parse one request line. Answers [ok? message-or-error]."
  (protect (json/parse line)))

(defn serve-connection [in-port out-port]
  "JSON-RPC line loop over one connection (stdio or a socket stream). The
   connection receives notifications while the loop runs."
  (open-connection out-port)
  (defer (close-connection out-port)
    (parameterize ((*stdin* in-port) (*stdout* out-port))
      (forever
        (let [line (port/read-line (*stdin*))]
          (when (nil? line)
            (eprintln "connection closed")
            (break))
          (if (> (length line) 10000000)
            (send-response (jsonrpc-error nil -32600 "request too large"))
            (unless (empty? line)
              (let [[ok? msg] (parse-request line)]
                (if (not ok?)
                  (begin
                    (eprintln "JSON parse error: " (err-msg msg))
                    (send-response (jsonrpc-error nil -32700 "parse error")))
                  (let [response (handle-request msg)]
                    (unless (nil? response)
                      (send-response response))))))))))))

(eprintln "elle-mcp server starting (v" server-version ")")
(eprintln "  store: " store-path)

; Populate primitives synchronously (fast).
(populate-primitives)
(eprintln "  primitives: loaded")

; Rust population runs as a concurrent fiber — yields between files so
; the stdin loop remains responsive throughout.
(ev/spawn (fn []
  (let [count (populate-rust)]
    (eprintln "  rust: " count " files loaded")
    (assign populated {:jsonrpc "2.0"
                       :method "notifications/model/populated"
                       :params {:primitives true :rust count}})
    (notify-all populated))))

(defn reanalyze [path]
  "Analyze the file at PATH again, and announce each function whose
   signal changed since the analysis the cache held."
  (let* [key (file-key path)
         old-analysis (get analysis-cache key)
         old-sigs (when old-analysis (snapshot-signals old-analysis))]
    (invalidate-cache key)
    (let* [new-sigs (snapshot-signals (get-or-analyze key))
           diff (when old-sigs (diff-signals old-sigs new-sigs))]
      (when (and diff
                 (or (not (empty? (get diff :added)))
                     (not (empty? (get diff :removed)))
                     (not (empty? (get diff :changed)))))
        (notify-all (build-notification key diff)))
      (eprintln "  re-analyzed: " key))))

; One save can give several events: a write truncates the file, then fills
; it. So a file is analyzed once it has had no event for watch-quiet
; seconds and no analysis of it runs; the analysis then sees the finished
; file. watch-latest maps a file's key to the count of its latest event.
; Each event starts a fiber that waits; a fiber whose count is no longer
; the latest leaves the file to the fiber of the later event.

(def watch-quiet 0.25)
(def watch-latest @{})

(defn reanalyze-when-quiet [path]
  "Re-analyze the file at PATH once its events go quiet and no analysis
   of it runs."
  (let* [key (file-key path)
         n (inc (or (get watch-latest key) 0))
         latest? (fn [] (= (get watch-latest key) n))]
    (put watch-latest key n)
    (ev/spawn (fn []
      (ev/sleep watch-quiet)
      (while (and (latest?) (get analyzing-map key))
        (ev/sleep watch-quiet))
      (when (latest?)
        (let [[ok? err] (protect (reanalyze key))]
          (unless ok?
            (eprintln "  watch error for " key ": " (err-msg err)))))))))

; Watcher fiber — restarts on crash, capped at 5 attempts.
(eprintln "  watch: enabled")
(ev/spawn (fn []
  (var restarts 0)
  (while (< restarts 5)
    (let [[ok? err] (protect
            (watch:each (watch:start "." :filter ".lisp")
              (fn [event]
                (let [path (get event :path)]
                  (when (and (string/ends-with? path ".lisp")
                             (contains? |:create :modify| (get event :kind)))
                    (reanalyze-when-quiet path))))))]
      (unless ok?
        (eprintln "  watcher crashed (" (inc restarts) "/5): " (err-msg err))
        (assign restarts (inc restarts))
        (ev/sleep 1))))))

;; Dispatch: stdio mode runs the loop on the process ports; listen mode
;; accepts connections and serves each in its own fiber.
(def listen (find-listen))

(if (nil? listen)
  (serve-connection (*stdin*) (*stdout*))
  (let [listener (if (= (get listen :kind) :unix)
                   (unix/listen (get listen :path))
                   (tcp/listen (get listen :addr) (get listen :port)))]
    (eprintln "  listening: " (if (= (get listen :kind) :unix)
                                (get listen :path)
                                (string (get listen :addr) ":" (get listen :port))))
    (forever
      (let [conn (if (= (get listen :kind) :unix)
                   (unix/accept listener)
                   (tcp/accept listener))]
        (ev/spawn (fn [] (serve-connection conn conn)))))))

) ; end parameterize
