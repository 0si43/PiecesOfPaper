- [x] Keep one document open per canvas and save pending strokes before suspension (issue #336, PR #345)
  - Cause measured before fixing: 20 saves left 20 `NoteDocument`s registered as file presenters, and
    each save after the first took 540–700 ms instead of about 15 ms. Termination on the reporter's
    device is inferred, not reproduced
  - `CanvasSession` owns the save queue that lived in `CanvasView`; `NoteRepository.beginEditing` /
    `endEditing` own the open document
  - The 1.5 s debounce is capped at 10 s, since continuous handwriting would otherwise never save
  - A failed creation leaves a `.closed` document registered; only `removeFilePresenter` releases it
  - The list's thumbnail reopened the note on the canvas after each autosave and could deadlock with
    the next save, silently stopping all later ones. Notes on a canvas are now never opened a second
    time; the thumbnail refreshes after the canvas closes
  - The device check listed in the PR is still open
