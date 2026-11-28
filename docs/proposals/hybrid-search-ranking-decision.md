# Hybrid search ranking: owner decision

Status: decided 2026-11-28, option B (word matches first). Item TOOLS-MCP-2 in
REVIEW.md. Implemented in the MCP search engine (`Tools/TranscriptedMCP`):
`SearchQuery.swift`, `SearchRanking.swift`, `TranscriptIndex+WordSearch.swift`,
`TranscriptIndex+Context.swift`, `SemanticSearchFusion.swift`.

## Behavior before the decision

- `search` defaulted to hybrid. Reciprocal-rank fusion added the lexical and
  semantic candidate lists, ranked their union and cut it to the limit, so a
  semantic candidate could displace an exact lexical hit.
- The full-text query required every typed word, filler included, in one row,
  so most plain-English questions had no lexical candidates and the answer was
  whatever the on-device sentence embedding ranked first. That embedding ranks
  by sentence shape more than topic.
- Meetings, dictation and writing were fused by rank within each kind, so the
  first item of every kind tied and the list alternated kinds.
- Dictation and writing counts stopped at the limit plus one, and semantic
  near-matches inflated the meeting count.

## Choose the ranking contract

- [ ] A. Keep reciprocal-rank fusion and its fixed output limit. Describe the
      result as a relevance-ranked mixture that can omit lexical candidates.
- [x] B. Reserve lexical candidates first, then fill remaining slots with
      semantic-only candidates. Define exactly which lexical ordering and
      limits this protects before changing what agents see first.

Owner fill-ins:

- Selected ranking contract and user-facing explanation: B. `results` holds
  word matches only in `hybrid` (still the default) and `lexical`. A word
  match is an item whose best passage holds at least two of the query's
  content words, or one word carrying at least half of the query's weight.
  Each result carries `score` (0 to 1, the weighted share of the query's
  content words found together in its best passage, rare words weighted more),
  `match: "words"` and `matched_terms`. The reply says what ran (`mode_used`,
  `semantic_ready`), how good the best match is (`match_quality`: `strong` at
  a score of 0.5 or more, `weak` below, `none` without word matches), and which
  words were searched and which appear nowhere (`query_terms`,
  `missing_terms`). Meaning-only items never displace or mix into `results`.
  In `hybrid` they may appear in `loose_matches` (at most 3, only when word
  matches are fewer than `count`, only above a similarity floor).
  `mode: "semantic"` returns meaning matches in `results`, flagged
  `"match": "meaning"`.
- Whether the contract applies to meetings, dictations and cross-kind context:
  yes, to all of them. Meetings (transcript turns and summary documents),
  dictation and writing are scored on one scale and ranked in one list by
  `score`, then full-text relevance of the best passage, then newer first.
  A meeting is scored by its best window of up to 4 neighboring turns or its
  summary, never by how many lines it has.
- Behavior when lexical results alone exceed the requested limit: `results`
  is the top `count` word matches. The ranked pool is every qualifying item,
  independent of `count`, so a larger `count` only extends the list and never
  reorders its top. `total_items_matched` counts every word match in scope and
  `truncated` is true when some were left out. Meaning search adds nothing to
  `results` in this case and `loose_matches` is absent.
- Evidence and representative query set: two private question sets with known
  answers written from the owner's own captures (sentence-style questions,
  keyword queries, time-anchored and person questions across meetings,
  dictation and writing), plus questions whose answer is not in the library and
  a nonsense query. Each was run through the real server against the real
  library, warm and on a cold start, as plain questions and as keyword
  rewrites, scoring the rank of the right capture (top 1, top 3, top 10,
  reciprocal rank). Word-first ranking found the right capture in the top 10
  far more often than fusion, put it first in most cases, gave the same word
  results cold and warm, and returned no results for every no-answer question
  and the nonsense query. Meaning-only candidates never held a right answer
  that word search missed, and their similarity for unrelated lines overlapped
  their similarity for related ones, so the `loose_matches` floor is set above
  anything the on-device model produces and `loose_matches` is empty by
  default. A stronger embedding model can lower the floor. The measurements
  stay with the owner.

## Validation boundary

Package tests (`Tools/TranscriptedMCP/Tests/TranscriptedMCPTests/`) pin the
contract with invented fixtures: the reply builder's limits and loose-match
rules on pure values, and the engine through a real index for plain
questions, filler-only queries, FTS syntax, passage scoring against long
recordings, count stability, real counts, nonsense queries, writing, cold
versus warm, and truthful mode reporting with no embedding backend. They do
not measure ranking quality on real captures; that evidence comes from the
private question sets above and should be re-run when the scoring rules, the
stop words or the embedding model change.
