# KTerm project instructions

## UI work

Before building or changing any screen, read the project's UI skill:
`.claude/skills/ui-craft/SKILL.md`. It is the `ui-craft` skill by Achref Arabi
(MIT license, https://github.com/Achref23illi/ui-craft), with its text references and
helper scripts in `.claude/skills/ui-craft/`. The upstream contact-sheet image library
is not checked in to keep the repo small; run `python3
.claude/skills/ui-craft/scripts/refs.py "<pattern>"` from the skill folder to get the
rules, patterns, and measured recipes for a screen.

All screens in KTerm follow one shared style:

- **Terminal**: one editable `UITextView`; Menlo for the terminal, prompt, and input.
  Terminal colors: background `#090A0C`, output `#E0E6E0`, accent/green `#59E685`,
  folder blue `#66B8FF`, error `#FF6161`.
- **Chrome and settings**: system sans-serif (SF), dark grouped cards on the terminal
  ground, 16 pt screen gutter, 12 pt card radius, 44 pt minimum touch targets, settings
  rows 44–56 pt with 15/600 labels and 13 grey footnotes.
- **Color**: the green accent is for the primary action, the selected/changed value, and
  the prompt user; everything else is ink and greys.
- **Controls**: use native iOS conventions and direct controls suited to the value.
  Numeric settings use label · value · − | + steppers (44 pt buttons, press-and-hold
  repeat, visible Reset when changed), with a live preview; avoid sliders and wheels
  for font size. Destructive actions are last and red.
- **Sheets**: settings and transient tasks rise as sheets or modals with a 17/600
  centered title and a Done/Cancel action in the top right. Keep sheets fitting without
  scrolling.
- **Accessibility**: every control has a clear accessibility label; touch targets stay
  at least 44 pt; secondary text stays at least 13 pt.
