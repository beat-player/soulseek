-- Soulseek for beat. Everything is registered through the plugin handle; the names are all under
-- `soulseek:` so another plugin can have its own `search` page or `download` overlay without a
-- clash.


return {
	name = "soulseek",
	version = "0.1.0",
	requires = { ["beat-ui"] = "^0.1.0" },
	setup = function(beat)
		-- Before the service, which reads the account from these settings when it starts.
		local settings = require("beat-soulseek.beat.ui.settings")
		beat.settings({ title = "Soulseek", defaults = settings.defaults, view = settings.view, height = settings.height })

		beat.service("soulseek:service", require("beat-soulseek.beat.service"))

		beat.page("soulseek:search", require("beat-soulseek.beat.ui.search"))
		beat.overlay("soulseek:folder", require("beat-soulseek.beat.ui.folder"))
		beat.overlay("soulseek:menu", require("beat-soulseek.beat.ui.menu"))

		-- The bird is a glyph of the plugin's own face; the codepoint is the one tools/build-icon-font.cjs gives it.
		beat.icon("soulseek:logo", { face = require("beat-soulseek.beat.icon_font"), codepoint = 0xE000 })

		beat.nav(
			{ id = "soulseek:search", title = "Soulseek", icon = "soulseek:logo", page = { kind = "soulseek:search" }, order = 70 }
		)
	end
}
