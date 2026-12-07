[{:name "make-counter is silent"
  :query "ASK { ?f <urn:elle:name> \"make-counter\" ; <urn:elle:signal-silent> \"true\" }"
  :expect true}
 {:name "add is not silent"
  :query "ASK { ?f <urn:elle:name> \"add\" ; <urn:elle:signal-silent> \"true\" }"
  :expect false}]
