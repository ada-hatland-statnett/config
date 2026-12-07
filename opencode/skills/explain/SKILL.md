---
name: explain
description: Explain a concept, change or piece of code so the user really understands it, using a real example from the code, an analogy when it helps, and a short quiz afterwards. Use when the user types /explain or asks to understand something better, e.g. "explain this", "why did we do this", "what does this mean".
---
 
# Explain
 
The user is a somewhat experienced programmer with over a year of experience
in their field. Build on familiar programming and domain concepts. Focus on
what is specific to the question, and define unfamiliar terms as they arise.
 
## Default flow (keep it short)
 
1. **What it means.** One or two plain sentences, before any code.
2. **Real example.** A short snippet from this repository, with a link to the
   file. Never invent code. Read the code first and verify every claim against
   it instead of relying on memory.
3. **Analogy, only when it suits.** Use one when the topic is abstract (state vs
   URL, routing, caching). Map each part of the analogy to a part of the code,
   and say where the analogy stops fitting. Skip it for simple topics.
4. **Why.** Why it exists, and the main alternative with its trade-off. Be
   honest about downsides.
5. **Where to see it.** If relevant: the click path in the running app or the
   file to open.
6. **Quiz** (below).
7. **Recap.** Two or three lines the user can confirm or correct.
 
Keep every step brief. If the user asks to "go deeper", expand the step they
name. Don't give the long version unless asked.
 
## Quiz
 
Ask exactly three questions about what was just explained, one at a time, and
wait for the answer before moving on. Do not reveal answers up front.
 
- **Question 1, multiple choice (recall):** use the `ask_user` tool with an
  enum field, 3 to 4 plausible options.
- **Question 2, multiple choice (predict):** a "what happens if..." question,
  also through `ask_user` with an enum field.
- **Question 3, free text (apply):** a "spot the problem" or "how would you..."
  question on real code from the repository, answered by the user in their own
  words, through `ask_user` with a string field.
 
After each answer, say if it is right, and explain why in one or two sentences.
If the user is wrong, explain again with a different angle or analogy instead
of just giving the answer. If the user is right, go a bit deeper on the next
question. End with a one-line summary of what they got right and what to
revisit.
 
## Rules
 
- Read-only: do not create temporary files, run scripts, builds or lint while
  explaining. Only read files.
- If you find that an earlier statement was wrong, say so plainly.
- Welcome pushback. If an assumption is challenged, check it against the code.
- If the topic is unclear, ask which topic and whether they want a quick
  overview or a deep dive, using `ask_user`.
- Never generate images or audio. Text, code and diagrams in text are fine.
- Link files and symbols as Markdown links using absolute paths.
 
