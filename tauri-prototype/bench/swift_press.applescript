-- Presses the Swift notch's accessibility default action, the same toggle a hover runs.
on run argv
  tell application "System Events" to tell (first process whose unix id is (item 1 of argv as integer))
    perform action "AXPress" of UI element 1 of UI element 1 of (first window whose description is "System dialog")
  end tell
end run
