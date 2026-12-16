@tool
extends EditorPlugin
## Enabling the plugin registers the Truth autoload (res://addons/truth/truth.gd); it does nothing until started.


func _enable_plugin() -> void:
	add_autoload_singleton("Truth", "res://addons/truth/truth.gd")


func _disable_plugin() -> void:
	remove_autoload_singleton("Truth")
