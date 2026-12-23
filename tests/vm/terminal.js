// A real GTK window with a known PID and one terminal.
imports.gi.versions.Gtk = "3.0";
imports.gi.versions.Vte = "2.91";
const { Gio, Gtk, Vte } = imports.gi;
Gtk.init(null);
const window = new Gtk.Window();
const terminal = new Vte.Terminal();
window.add(terminal);
terminal.set_size(100, 28);
terminal.connect("contents-changed", () => {
  const stream = Gio.MemoryOutputStream.new_resizable();
  terminal.write_contents_sync(stream, 0, null);
  stream.close(null);
  const text = imports.byteArray.toString(stream.steal_as_bytes().get_data());
  if (text.includes("desktop-test")) Gtk.main_quit();
});
window.show_all();
window.present();
terminal.spawn_sync(0, null, ["/bin/bash", "--norc"], null, 0, null, null);
Gtk.main();
