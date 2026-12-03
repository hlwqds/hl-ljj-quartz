idf_component_register(SRCS "lab_ot_tap.c"
                       INCLUDE_DIRS "include"
                       PRIV_REQUIRES openthread esp_timer)
if(CONFIG_LAB_OT_TAP)
    # lab_ot_tap.c logs how every transmission attempt ended, see __wrap_otPlatRadioTxDone().
    target_link_libraries(${COMPONENT_LIB} INTERFACE "-Wl,--wrap=otPlatRadioTxDone")
endif()
