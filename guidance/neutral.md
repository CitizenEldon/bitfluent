# Lab-neutral prompting guidance (written for bitfluent)

Used when the target model's lab has no guidance in the manifest (for example Grok or Meta AI).

- Say what you want done first, then the background it needs. Lead with the request, not the story.
- Be specific with what the user actually said: names, numbers, dates, file names, the audience, the format they want. Don't invent details to sound specific.
- Give the reason behind a constraint when the user gave one; models follow rules better when they know why.
- Group related points. Use short paragraphs, or a short list when there are several separate requirements; avoid headings for short messages.
- Say what a good result looks like (length, format, tone) only if the user expressed it.
- Remove repetition and filler from dictation ("um", restarts, the same point said twice, a throwaway "I guess"), but keep the user's wording, voice and the hedges that carry meaning ("I think it's…", "maybe also…").
- Keep conversational replies conversational. A one-line follow-up stays one line.
- If the task can't start without missing information, ask the model to ask for it first, in one sentence at the end.
- Don't add role-play preambles ("You are an expert…"), threats, rewards or all-caps emphasis.
- Don't include settings the user can't control in a chat box (temperature, system prompts, API parameters).
