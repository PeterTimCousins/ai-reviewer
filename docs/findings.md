# Findings and scores

What a finding is, what its score means, and how the verdict follows from it.

## How findings are scored

Every finding is one line, `[score|category] path:line - explanation`. The app
sets the scale, the verdict and what counts as a finding in any project; the
instruction set says what matters in yours. The Agents page shows the app's own
rules under "What every agent is told".

A finding names something that can go wrong. Style, naming and repetition are not
findings by themselves; upkeep counts only when a later change can go wrong while
every check still passes.

The score says how bad the result is for whoever it happens to if nobody fixes it,
not how sure the reviewer is.

| Score | Meaning |
| --- | --- |
| 95-100 | In ordinary use, money or data is lost, taken or shown to the wrong person, or the system stops. |
| 90 | Somebody in an ordinary situation loses something they are owed, cannot go on, or gets access they should not have. |
| 80 | The same, in a situation that is unusual but will happen. |
| 50-70 | Something goes wrong and can be put right without loss, or the loss takes several unlikely things at once. |
| 30-40 | A document, a test or a second copy of a rule can lead the next person to a wrong decision. |
| 10-20 | A loose end, such as a comment that is no longer true. |

The verdict comes from the highest score in the report: `FAIL` at 95 or above,
`WARN` at 80 or above, otherwise `PASS`. A `PASS` can therefore carry findings.
Those are minor notes: they are reported so that a pattern, or a small sign of a
larger problem, is not lost, and they never change the verdict. Reviewers are
told to use the whole scale and to say when a minor issue repeats or points at
something bigger.

Findings are listed highest score first. `category` is always the category of
the specialist that raised the finding, whatever label the model wrote, so
findings can be grouped by specialist. Reviewers point at the line that causes a
problem, not at every place that shows it. When several name the same problem in
the same file, it is listed once, in the words of the highest score, with everyone
who raised it.
