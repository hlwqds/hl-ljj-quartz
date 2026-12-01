idf_component_register(SRCS "esp_ot_br.c"
                       PRIV_REQUIRES openthread esp_wifi esp_coex nvs_flash esp_http_server
                                     console esp_event esp_netif lwip
                       INCLUDE_DIRS ".")
