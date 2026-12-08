import QtCore

// The one file history sync writes: the request for the helper, as a single INI value
// ([General] request=<hex>), in the private directory HistorySyncTransport allocated. See
// HistorySyncTransport.qml.
//
// Created only by URL, from HistorySyncTransport, when the first request is made - never
// named as a type. A QtCore that is missing or broken then costs history sync alone, with
// status "unavailable", rather than the whole applet failing to load (the rule the
// layer-shell overlays follow for the same reason, #58), and nothing here is touched on
// plasmashell's startup path.
Settings {
}
