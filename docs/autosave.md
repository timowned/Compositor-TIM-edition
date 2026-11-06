# Autosave on exit

Autosave on Exit is enabled by default in the Compositor application menu. Closing a tab or window, or quitting normally, waits for in-flight saves and writes modified documents before closing them. Disabling the setting restores Save / Cancel / Don’t Save confirmation.

Saved projects update their existing `.comp` files. Unsaved projects use a readable unique name in the Compositor subfolder of the folder granted through the native directory picker (Documents is offered initially). The security-scoped bookmark persists across launches. Autosave Folder… lets the user choose or authorize the folder again. Filenames are reserved exclusively before writing, so existing projects are never selected as new destinations.

If the original location or Documents grant is unavailable, a complete native project is saved under Application Support/Compositor/Recovered Projects in the sandbox container. A notification identifies that location and offers Show in Finder. Recovery copies appear in Open Recent and can be moved using Save As. If recovery also fails, the document stays open and modified, with instructions to use Save As.

All saves use the existing complete project snapshot and coordinated atomic ProjectStore writer. This behavior does not change the native project format. Pending canvas operations use the existing close lifecycle: gradients and moves commit; unconfirmed filter dialogs cancel; docked adjustments finish before saving.
