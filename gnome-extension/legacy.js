// GNOME Shell 3.36 and 42 load extensions through init().
const { Gio } = imports.gi;

function init() {
  return new RecallFocus();
}
