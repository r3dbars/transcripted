# Hybrid search ranking: owner decision

Status: decided 2026-11-28, option B (word matches first). Item TOOLS-MCP-2 in
REVIEW.md. Implemented in the MCP search engine (`Tools/TranscriptedMCP`):
`SearchQuery.swift`, `SearchStopWords.swift`, `SearchRanking.swift`,
`WordSearchScoring.swift`, `TranscriptIndex+WordSearch.swift`,
`TranscriptIndex+Context.swift`, `SemanticSearchFusion.swift`.

In plain words: today the default ranking is word matching. Meaning search
runs only when `mode: "semantic"` is asked for. `loose_matches` stays off until
a better embedding model ships, so the default `hybrid` mode does not call the
embedder at all and reports `mode_used: "lexical"`.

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
  match is an item with a passage holding at least one of the query's content
  words that is not a common word (one found in a large share of the rows
  searched, in any language); items holding more of the words, and rarer ones,
  rank higher. A query of only filler or common words needs every word. A word
  with inner punctuation ("o'clock", "follow-up", "1.1.78") is one word, and a
  named meeting speaker counts as a word of that meeting. Each result carries
  `score` (0 to 1, the weighted share of the query's content words found
  together in its best passage, rare words weighted more, words found nowhere
  left out), `match: "words"` and `matched_terms`. The reply says what ran
  (`mode_used`, `semantic_ready`), how good the best match is
  (`match_quality`: `strong` only when every word was found somewhere, the
  best passage holds at least two of them, or the only one, at a score of 0.6
  or more, and the query was not filler only; `weak` for any other word match,
  with a `note` naming the absent words or what the top result lacks; `none`
  without word matches), and which words were searched and which appear
  nowhere (`query_terms`, `missing_terms`). Meaning-only items never displace
  or mix into `results`. In `hybrid` they may appear in `loose_matches` (at
  most 3, only when word matches are fewer than `count`, only above a
  similarity floor); with the floor above 1 today, `hybrid` skips meaning
  search. `mode: "semantic"` returns meaning matches in `results`, flagged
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
  far more often than fusion, put it first in most cases, and gave the same
  word results cold and warm and for any `count`. No no-answer question came
  back `strong`: each was `weak` with the absent word named, or `none`, and the
  nonsense query returned no results. A `strong` reply had the right capture
  first far more often than a `weak` one, which is what the 0.6 threshold was
  picked for. Meaning-only candidates never held a right answer that word
  search missed, and their similarity for unrelated lines overlapped their
  similarity for related ones, so the `loose_matches` floor is set above
  anything the on-device model produces and `loose_matches` is off. A stronger
  embedding model can lower the floor. The measurements stay with the owner.

## Validation boundary

Package tests (`Tools/TranscriptedMCP/Tests/TranscriptedMCPTests/`) pin the
contract with invented fixtures: the reply builder's limits and loose-match
rules on pure values, and the engine through a real index for plain
questions, filler-only and common-word queries, punctuated words, misspelled
and absent words, words never said together, named speakers, FTS syntax,
passage scoring against long recordings, count stability, real counts,
nonsense queries, writing, cold versus warm, a hybrid search that never calls
the embedder, and truthful mode reporting with no embedding backend. They do
not measure ranking quality on real captures; that evidence comes from the
private question sets above and should be re-run when the scoring rules, the
stop words, the common-word share or the embedding model change.
