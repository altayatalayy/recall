import Gio from "gi://Gio";

const schema = "org.gnome.shell";
const uuid = "recall-focus@recall.local";
const source = Gio.SettingsSchemaSource.get_default();

if (source?.lookup(schema, true)) {
  const settings = new Gio.Settings({ schema_id: schema });
  const enabled = "enabled-extensions";
  const disabled = "disabled-extensions";

  if (ARGV[0] === "install") {
    // Respect an explicit disable on subsequent installs.
    const extensions = settings.get_strv(enabled);
    if (!extensions.includes(uuid) && !settings.get_strv(disabled).includes(uuid)) {
      if (!settings.set_strv(enabled, [...extensions, uuid])) {
        throw new Error("Cannot enable Recall Focus");
      }
    }

    if (settings.get_boolean("disable-user-extensions")) {
      console.warn("GNOME user extensions are disabled. Enable them to use Recall Focus.");
    }
  } else if (ARGV[0] === "uninstall") {
    for (const key of [enabled, disabled]) {
      const extensions = settings.get_strv(key);
      const remaining = extensions.filter((id) => id !== uuid);
      if (remaining.length !== extensions.length && !settings.set_strv(key, remaining)) {
        throw new Error(`Cannot remove Recall Focus from ${key}`);
      }
    }
  }

  Gio.Settings.sync();
}
