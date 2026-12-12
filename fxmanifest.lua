-- FX Information
fx_version 'cerulean'
use_experimental_fxv2_oal 'yes'
lua54 'yes'
game 'gta5'

version '2.6.1'

ox_lib 'locale'

shared_scripts {
	'@ox_lib/init.lua',
}

server_scripts {
	'server/main.lua',
}

client_scripts {
	'client/compat/init.lua',
	'init.lua',
	'client/*.lua',
}

files {
	'locales/*.json',
	'web/**',
	'client/modules/*.lua',
	'client/framework/*.lua',
	'client/compat/resources/*.lua'
}

provides {
	'ox_target',
	'qtarget'
}

dependency 'ox_lib'
