# Mac Explorer features

A Finder alternative for daily use. The goal is a tailored UI, because Finder's is not satisfactory.

## Principles

- Rely on existing macOS APIs and standard macOS tools and mechanisms that are unlikely to change or be removed in upcoming macOS versions. Simplicity and stability are key.
- Do not reinvent the wheel, least of all for critical file operations.
- The goal is not a more performant Finder. The app must still be speedy and reliable.
- Interface in English and French.

## Persisted view layout (key feature)

Finder's rules do not work. Here:

- A folder always reopens in the layout last chosen for it, in any window.
- Every other folder keeps its own layout. Nothing is inherited, and there is no setting to activate.
- A folder whose layout was never chosen opens in the default: list view.
- On request, a folder's layout can be applied to all its subfolders.

## Views

- List view (the default), similar to Finder's
- Thumbnail view with a slider to change the size of the thumbnails: a more pleasant way to view images than Finder's

## Sidebar (left)

- Favorites and Locations
- Import the favorites present in Finder (not built yet)
  - Finder offers no current API for this, and the file holding its favorites is protected by macOS. The only route that needs no Full Disk Access is `LSSharedFileList`, deprecated since macOS 10.11 but still working on macOS 27.2. So: a one-time import on request, copied into the app's own favorites, that says so plainly if macOS returns nothing.

## Preview pane (right)

- Fully resizable with no maximum width (Finder has a maximum). A limit may be offered in Settings, but an unconstrained width must remain possible.

## Path

- Editable path
- Copy Path button next to the path, on its left (not built yet: the button is in the toolbar today)

## Toolbar

- Open in Terminal (the default terminal is editable in Settings)

## Right-click contextual menu in a folder

- create a new file
- create a new folder
- rename
- delete
- paste
- copy
- cut (Windows-like)

## Drag and drop

Required (not built yet).

## Later

- Folders that expand in place in the list view, as in Finder
