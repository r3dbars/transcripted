# Hybrid search ranking: owner decision

Status: decided 2026-11-28, option B (word matches first) for word search,
then the same day meaning-led ranking for `hybrid` once a capable embedding
model is installed (see "Meaning ranking" below). Item TOOLS-MCP-2 in
REVIEW.md. Implemented in the MCP search engine (`Tools/TranscriptedMCP`):
`SearchQuery.swift`, `SearchStopWords.swift`, `SearchRanking.swift`,
`WordSearchScoring.swift`, `TranscriptIndex+WordSearch.swift`,
`TranscriptIndex+Context.swift`, `SemanticSearchFusion.swift`, and for
meaning `MeaningPassages.swift`, `MeaningStore.swift`, `MeaningSearch.swift`,
`MeaningRanking.swift`.

In plain words: with the optional search model installed, the default
`hybrid` mode ranks by meaning plus a small bonus for the query's words.
Without it, and always in `lexical` mode, ranking is the word matching below,
unchanged. The earlier on-device sentence embedding and `loose_matches` are
gone.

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

Owner fill-ins (still the word contract; for `hybrid` with meaning vectors
the follow-up below replaces the parts about meaning-only items, and
`loose_matches` no longer exists):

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

## Meaning ranking (follow-up decision, 2026-11-28)

The word contract above is what `lexical` mode always runs, and what `hybrid`
runs whenever no meaning vectors are available (model not installed, index not
built yet for anything in scope, or the query could not be embedded).

When vectors are available, `hybrid`:

- cuts every capture into passages: windows of neighboring meeting turns of
  about 80 words, as `Speaker: text` lines; each meeting summary; dictation and
  writing entries. Summaries, entries and long turns split at about 160 words
  and at a 1,200-character budget in which Chinese or Japanese characters and
  long unbroken runs (links, code) count double, so no passage is over the
  embedding process's 512-token limit. A meeting's tiny last window joins the
  one before it; other passages under 30 characters get no vector (word
  matching still finds them); passages under 80 characters lose up to 0.05
  similarity. A meeting's real title goes in the summary passages' prompt
  only: on every window it pulled each window toward the meeting's overall
  topic and reworded questions about one moment found their meeting less
  often;
- scores each passage `cosine - short penalty + 0.10 x the share of the query's
  content words present in it`, scores a capture by its best passage, and ranks
  every kind in one list under the usual kind and date filters;
- with a `speaker` filter, uses only meeting windows where at least 90% of the
  words are that person's, and shows only their turns: a result is never
  ranked on what someone else said to them. Their other turns are found by
  words;
- never uses a passage cut from a capture the word index no longer has, or
  from an older version of it; until it is cut again, that capture competes on
  its words;
- keeps word matches that have no usable vector in the same list on their word
  score, so nothing found by words is lost while indexing is partial;
- shows a capture found only by meaning from a similarity of 0.70, and returns
  nothing (`match_quality: "none"`) when no capture in scope holds any query
  word and nothing reaches 0.80. `total_items_matched` counts the word matches
  plus those meaning matches, so it and `truncated` stay real (unrelated text
  sits from about 0.6 up with this model; every right answer found by meaning
  alone sat at 0.71 or above).

`semantic` mode ranks by similarity alone. Every result carries `score`,
`match` (`"words"` when the item also matched by words), `matched_terms` and
`similarity`. `mode_used` says what ran and `semantic_ready` is true only when
vectors were used; `semantic_progress` shows indexing. `match_quality` is
never `strong` while a query word is in no capture; otherwise it is `strong`
when the word rule above holds for the top result, or when the top result is
very close in meaning (0.78), clearly ahead of the next one (0.03), and its
passage holds two of the query's words (or its only one); `weak` for any other
result, with a `note` that names missing words and says when the evidence is
thin; `none` with nothing worth showing.

If the embedding process does not answer a query within 5 seconds, or fails,
meaning search pauses for 30 seconds: searches are word searches with a note,
and `status` says `unavailable` until it resumes. Without the model, replies
are exactly the word search's.

Evidence: the same private question sets as above plus a set of reworded
questions written to share few words with the captures. Meaning-led ranking
held word matching's results on the first two sets and improved them in the
top 3 and top 10, and found the right capture in the top 3 several times as
often on the reworded set. No no-answer question came back `strong`. Made-up
words return nothing; off-topic questions made of real words come back `weak`
with loosely related results. The thresholds rest on about a hundred
questions and four no-answer ones, so re-tune them when more real no-answer
questions exist. The measurements stay with the owner.
