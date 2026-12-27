// Open GNOME's on-screen keyboard when a text field gets focus in touch mode.
//
// GNOME opens the keyboard only when the app asks for it. Chrome never asks:
// "Text-input-v3 does not support input panel show/hide yet"
// (wayland_input_method_context.cc, Chrome 158). It does report that a field
// has focus and where the cursor is, so that report is used as the request.
//
// Opens once per focus. If someone closes the keyboard while the field still
// has focus, it stays closed. GNOME itself hides it when focus leaves.
import Clutter from 'gi://Clutter';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';

export default class OskOnFocus extends Extension {
    enable() {
        this._handled = false;
        this._seat = global.stage.context.get_backend().get_default_seat();
        Main.inputMethod.connectObject(
            'cursor-location-changed', () => this._onCursor(),
            // OFF is sent shortly after focus leaves a field.
            'input-panel-state', (_im, state) => {
                this._handled = state !== Clutter.InputPanelState.OFF;
            }, this);
    }

    disable() {
        Main.inputMethod.disconnectObject(this);
        this._seat = null;
    }

    _onCursor() {
        if (this._handled || !Main.inputMethod.currentFocus ||
            !this._seat.get_touch_mode())
            return;
        this._handled = true;
        Main.keyboard.open(Main.layoutManager.focusIndex);
    }
}
