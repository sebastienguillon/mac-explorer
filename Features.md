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
- Copy Path button next to the path, on its left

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

- Drag items out of the list or the thumbnails: to a folder in any window, to the sidebar, to other apps, and to the Trash in the Dock
- Drop files on a folder (its row or its thumbnail), into the folder shown, or on a favorite or a location in the sidebar
- Finder's rules: items move within a volume and are copied to another one; ⌥ copies, ⌘ moves
- A drop does what a paste does: the same question when a name is taken, the same progress and Stop, the same Undo
- Not built yet:
  - items another app promises instead of handing over as files (a Mail attachment, a photo from Photos, an image from a web page)
  - dropping on an alias or a symbolic link to a folder
  - folders that spring open when a drag is held over them

## Later

- Folders that expand in place in the list view, as in Finder
