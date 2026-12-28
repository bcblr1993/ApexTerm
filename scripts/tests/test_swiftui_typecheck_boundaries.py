"""Keep the two hosted-SwiftUI compiler hot spots split into small expressions.

The real regression test is the CI Swift build. These source guards prevent
accidentally recombining the known failing expression chains.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def member(source, name):
    pattern = rf"^    private (?:var|func) {name}\b.*?\{{\n(.*?)^    \}}"
    match = re.search(pattern, source, re.M | re.S)
    if match is None:
        raise AssertionError(f"Missing independent view expression: {name}")
    return match.group(1)


class SwiftUITypecheckBoundariesTests(unittest.TestCase):
    def test_sftp_observers_are_split_and_still_cover_all_groups(self):
        source = (ROOT / "Sources/ApexUI/SFTP/SFTPView.swift").read_text()
        search = member(source, "fileBrowserSearchObservers")
        lifecycle = member(source, "fileBrowserLifecycleObservers")
        connection = member(source, "fileBrowserConnectionObservers")
        notifications = member(source, "observedFileBrowser")
        self.assertIn("TriggerSFTPFind", search)
        self.assertIn("onChange(of: showHiddenFiles)", search)
        self.assertIn("onChange(of: tabExternalEditSessions)", lifecycle)
        self.assertIn(".onDisappear", lifecycle)
        self.assertIn("onChange(of: connectionState == .connected)", connection)
        self.assertIn("SFTPDirectoryRefreshNeeded", notifications)
        for group in (search, lifecycle, connection, notifications):
            self.assertLessEqual(len(re.findall(r"\.on(?:Change|Receive|Appear|Disappear)\b", group)), 8)

    def test_workspace_tab_strip_is_split_from_base_and_drag_preview(self):
        source = (ROOT / "Sources/ApexUI/Workspace/WorkspaceView.swift").read_text()
        base = member(source, "workspaceBaseView")
        strip = member(source, "workspaceTabBar")
        button = member(source, "workspaceTabButton")
        preview = member(source, "workspaceTabDragPreview")
        self.assertIn("workspaceTabBar", base)
        self.assertNotIn(".dropDestination", base)
        self.assertIn("workspaceTabButton", strip)
        self.assertIn("workspaceAddTabButton", strip)
        self.assertIn(".dropDestination", button)
        self.assertIn("workspaceTabDragPreview", button)
        self.assertIn("Self.moveTab", button)
        self.assertIn("draggedTabID", preview)


if __name__ == "__main__":
    unittest.main()
