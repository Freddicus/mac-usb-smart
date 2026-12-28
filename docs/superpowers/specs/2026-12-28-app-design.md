# The app's design, reviewed

Status: built on 2026-12-28. The user asked for a professional review, and an overhaul if necessary, of an app that had grown one feature at a time. They like its clean look, so that stays.

## What was wrong

All 42 demo screens were looked at side by side. The colours, the headline and the drawings already belonged together. The rest had piled up:

- **Sidebar:** a heading for each device, so nothing was grouped, and "Not mounted" could stand there twice. Every stick and card carried a "no health data" sign that looked like a fault.
- **Pages:** each feature had brought its own heading, paragraph and button. There were three kinds of button, some above the drawing and some below it, and two blue ones on some pages.
- **Progress:** on the drive's label for a self-test, beside the drawing for a check, and without any drawing for a rescue. In dark mode, what was still to come was brighter than what was done.
- **Sizes:** "Unknown" and "Not reported" were as large as real values.
- **Linux cards:** "0 photos" on a card where nobody had looked for any.
- **A stick's headline** was about sticks in general, and not about this one.

## Decisions

1. **One order for every page:** the answer, what to do about it, the device with its facts or its progress, what was found, what else can be done.
2. **What else can be done is one list.** Each row says what it is, what it takes, and has its button in the same column. A new feature is a new row.
3. **One blue button at most.** It stands below the headline, where Stop is while something runs, or beside the question that it answers.
4. **The drawings are what makes the app recognizable.** Each page about a device has its drawing, also while it is copied, and the sidebar has them small. The label holds what is known, never how far a job has come.
5. **A symbol is a status.** Titles that aren't one have none.
6. **The sidebar groups by kind,** devices first and rescues below them, so that nothing moves away when a rescue starts. The second line says what is going on, else what is wrong, else the name that Finder shows.
7. **A stick that wasn't checked says so,** as a drive does that wasn't read, and still says that it doesn't report its health and shouldn't hold the only copy.
8. **A note about something that didn't work** stands below the buttons on a device's page, because it can be about any of them, or about Unmount. In a rescue it's a warning about the button, so it stands above.

## Left out

- Cards behind the sections, shadows and gradients: they add nothing to a list.
- A look for the title bar of its own: it made a seam over the sidebar.
- Another typeface: this is a Mac app, and the system's is the right one.
