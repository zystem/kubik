## Target: the document of an OOM floor, as it is read from a ConfigMap
## (`floorstore.decode`). Anybody who may write the ConfigMap can put anything there.
## Invariant: a document that decodes encodes to text that decodes again, and
## encoding that value again gives the same text.
include ./harness
import kubik/floorstore

fuzzTarget:
  var doc: FloorDoc
  try: doc = decode(input)
  except FloorError: return 0          # the documented answer (FloorSchemaError is one)
  let text = encode(doc)
  let again = decode(text)
  doAssert encode(again) == text, "encode(decode(encode(doc))) differs"
