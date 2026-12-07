# dawn_copy_runtime(<target>): puts what a program using Dawn needs at run time where it looks for it,
# after each build of <target>. The same function in source mode (CMakeLists.txt) and archive mode
# (DawnConfig.cmake), which set before including this file:
#
#   DAWN_RUNTIME_FILES  the library, and on Windows dxcompiler.dll
#   DAWN_FRAMEWORK      on iOS, the webgpu_dawn.framework folder
#
#   - Windows, macOS, Linux and Android: the files are copied beside the executable. An Android app
#     packages libwebgpu_dawn.so in its APK's lib/<ABI>/ folder instead (jniLibs in Gradle).
#   - iOS: the framework is embedded in the app bundle's Frameworks folder, where the app finds it
#     through the @executable_path/Frameworks run path. With the Xcode generator, Xcode embeds and
#     signs it; with any other, it is copied, and signing the app signs it.
function(dawn_copy_runtime Target)
	if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
		set_property(TARGET ${Target} APPEND PROPERTY BUILD_RPATH "@executable_path/Frameworks")
		set_property(TARGET ${Target} APPEND PROPERTY INSTALL_RPATH "@executable_path/Frameworks")
		if(CMAKE_GENERATOR STREQUAL "Xcode")
			if(TARGET webgpu_dawn)
				set_property(TARGET ${Target} APPEND PROPERTY XCODE_EMBED_FRAMEWORKS webgpu_dawn)
			else()
				set_property(TARGET ${Target} APPEND PROPERTY XCODE_EMBED_FRAMEWORKS "${DAWN_FRAMEWORK}")
			endif()
			set_target_properties(${Target} PROPERTIES
				XCODE_EMBED_FRAMEWORKS_CODE_SIGN_ON_COPY ON
				XCODE_EMBED_FRAMEWORKS_REMOVE_HEADERS_ON_COPY ON
				XCODE_ATTRIBUTE_LD_RUNPATH_SEARCH_PATHS "@executable_path/Frameworks"
			)
		else()
			add_custom_command(TARGET ${Target} POST_BUILD
				COMMAND ${CMAKE_COMMAND} -E copy_directory "${DAWN_FRAMEWORK}"
					"$<TARGET_BUNDLE_CONTENT_DIR:${Target}>/Frameworks/webgpu_dawn.framework"
				VERBATIM
			)
		endif()
	else()
		add_custom_command(TARGET ${Target} POST_BUILD
			COMMAND ${CMAKE_COMMAND} -E copy_if_different ${DAWN_RUNTIME_FILES} "$<TARGET_FILE_DIR:${Target}>"
			COMMAND_EXPAND_LISTS
			VERBATIM
		)
	endif()
	if(TARGET webgpu_dawn)
		# Source mode: the library, and DXC, are built before they are copied.
		add_dependencies(${Target} webgpu_dawn)
		if(TARGET dxcompiler)
			add_dependencies(${Target} dxcompiler)
		endif()
	endif()
endfunction()
