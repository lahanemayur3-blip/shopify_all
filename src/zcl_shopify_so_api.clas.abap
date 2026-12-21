"! Creates a sales order in the same S/4HANA Cloud system through the released OData V2 API
"! API_SALES_ORDER_SRV (communication scenario SAP_COM_0109), as one deep insert:
"!   header + one-time customer partners with document addresses + items + pricing conditions.
"! Needs an outbound communication arrangement for ZSHOP_SO_OUT (see README section "API setup").
CLASS zcl_shopify_so_api DEFINITION PUBLIC FINAL CREATE PUBLIC.

  PUBLIC SECTION.
    TYPES ty_header TYPE zi_shopify_hdr_mapping.
    TYPES tt_items  TYPE STANDARD TABLE OF zi_shopify_item_mapping WITH EMPTY KEY.

    "! Returns the new sales order number, or an error text
    METHODS create_sales_order
      IMPORTING is_order       TYPE ty_header
                it_items       TYPE tt_items
      EXPORTING ev_sales_order TYPE string
                ev_error       TYPE string.

CLASS-METHODS convert_timestamp
  IMPORTING iv_text      TYPE string
  EXPORTING ev_date      TYPE CHAR10
            ev_time      TYPE CHAR10
            ev_timestamp TYPE timestampl.

    "! Public so you can check the JSON in a test or the console
    METHODS build_payload
      IMPORTING is_order       TYPE ty_header
                it_items       TYPE tt_items
      RETURNING VALUE(rv_json) TYPE string.

    TYPES: BEGIN OF ty_addr,
             street_name    TYPE c LENGTH 60,
             street_suffix2 TYPE c LENGTH 40,
             street_suffix3 TYPE c LENGTH 40,
             street_suffix4 TYPE c LENGTH 40,
             street_suffix5 TYPE c LENGTH 40,
             overflow       TYPE string,      " anything that still didn't fit
           END OF ty_addr.
 TYPES ty_limits TYPE STANDARD TABLE OF i WITH EMPTY KEY.
    CLASS-METHODS split
      IMPORTING iv_address     TYPE CHAR255
                iv_city        TYPE string OPTIONAL
      RETURNING VALUE(rs_addr) TYPE ty_addr.
  PRIVATE SECTION.
    CONSTANTS:
      gc_service_root  TYPE string VALUE `/sap/opu/odata/sap/API_SALES_ORDER_SRV/`,
      gc_entity_set    TYPE string VALUE `/sap/opu/odata/sap/API_SALES_ORDER_SRV/A_SalesOrder`,
      " Partner functions as the API expects them (EN external codes): SP = sold-to (AG), BP = bill-to (RE)
      gc_pf_soldto     TYPE string VALUE `SP`,
      gc_pf_billto     TYPE string VALUE `BP`,
      gc_cond_sel      TYPE string VALUE `ZSEL`,
      gc_cond_dis      TYPE string VALUE `ZDIS`,
      gc_cond_shi      TYPE string VALUE `ZSHI`.

    "! JSON string literal with escaping, e.g. "abc"
    METHODS js
      IMPORTING iv_value      TYPE clike
      RETURNING VALUE(rv_val) TYPE string.

    "! Number as JSON string, e.g. "12.50" (works for char or numeric source fields)
    METHODS num
      IMPORTING iv_value      TYPE decfloat34
                iv_decimals   TYPE i DEFAULT 2
      RETURNING VALUE(rv_val) TYPE string.

    METHODS address
      IMPORTING iv_name        TYPE clike
                iv_street      TYPE clike
                iv_street2      TYPE clike
                iv_street3      TYPE clike
                iv_street4      TYPE clike
                iv_street5      TYPE clike
                iv_city        TYPE clike
                iv_zip         TYPE clike
                iv_region      TYPE clike
                iv_country     TYPE clike
                iv_phone       TYPE clike
                iv_email       TYPE clike
      RETURNING VALUE(rv_json) TYPE string.
ENDCLASS.


CLASS zcl_shopify_so_api IMPLEMENTATION.

  METHOD create_sales_order.
    CLEAR: ev_sales_order, ev_error.

    TRY.
        DATA(lo_dest) = cl_http_destination_provider=>create_by_comm_arrangement(
                          comm_scenario = 'ZSHOPIFY_MAPPING'          " custom outbound scenario
                          service_id    = 'ZSHOP_SO_API_REST' ).  " outbound service (ADT adds _REST)
        DATA(lo_client) = cl_web_http_client_manager=>create_by_http_destination( lo_dest ).
        DATA(lo_req)    = lo_client->get_http_request( ).

        " 1. Fetch CSRF token (same client instance keeps the session cookie for the POST)
        lo_req->set_uri_path( i_uri_path = gc_service_root ).
        lo_req->set_header_field( i_name = 'x-csrf-token' i_value = 'fetch' ).
        lo_req->set_header_field( i_name = 'Accept'       i_value = 'application/json' ).
        DATA(lo_resp) = lo_client->execute( if_web_http_client=>get ).
        DATA(lv_token) = lo_resp->get_header_field( 'x-csrf-token' ).

        " 2. Deep insert
        lo_req->set_uri_path( i_uri_path = gc_entity_set ).
        lo_req->set_header_field( i_name = 'x-csrf-token' i_value = lv_token ).
        lo_req->set_header_field( i_name = 'Content-Type' i_value = 'application/json' ).
        lo_req->set_text( build_payload( is_order = is_order it_items = it_items ) ).
        lo_resp = lo_client->execute( if_web_http_client=>post ).

        DATA(lv_code) = lo_resp->get_status( )-code.
        DATA(lv_body) = lo_resp->get_text( ).
        lo_client->close( ).

        " 3. Read result
        IF lv_code = 201.
          FIND FIRST OCCURRENCE OF PCRE `"SalesOrder"\s*:\s*"(\d+)"` IN lv_body SUBMATCHES ev_sales_order.
          IF ev_sales_order IS INITIAL.
            ev_error = `Sales order created, but its number was not found in the response`.
          ENDIF.
        ELSE.
          FIND FIRST OCCURRENCE OF PCRE `"value"\s*:\s*"([^"]*)"` IN lv_body SUBMATCHES ev_error.
          IF ev_error IS INITIAL.
            ev_error = substring( val = lv_body len = nmin( val1 = 200 val2 = strlen( lv_body ) ) ).
          ENDIF.
          ev_error = |API error { lv_code }: { ev_error }|.
        ENDIF.

      CATCH cx_http_dest_provider_error cx_web_http_client_error cx_web_message_error INTO DATA(lx).
        ev_error = |API call failed: { lx->get_text( ) }|.
    ENDTRY.
  ENDMETHOD.


  METHOD build_payload.
    " ---- Items with ZSEL / ZDIS -------------------------------------------------------
    DATA(lv_items) = ``.
    LOOP AT it_items INTO DATA(it).
      DATA(lv_conds) = |\{"ConditionType":{ js( gc_cond_sel ) },| &&
                       |"ConditionRateValue":{ num( CONV decfloat34( it-CurrentTotalPrice ) ) }\}|.
      IF CONV decfloat34( it-CurrentTotalDiscounts ) <> 0.
        " Discount sent as negative value; remove "* -1" if ZDIS handles the sign itself
        lv_conds = lv_conds &&
                   |,\{"ConditionType":{ js( gc_cond_dis ) },| &&
                   |"ConditionRateValue":{ num( CONV decfloat34( it-CurrentTotalDiscounts )  ) }\}|.
      ENDIF.

      lv_items = lv_items && COND string( WHEN lv_items IS NOT INITIAL THEN `,` ) &&
                 |\{"Material":{ js( it-Product ) },| &&
                 |"RequestedQuantity":{ num( iv_value = CONV decfloat34( it-LineItemQuantity ) iv_decimals = 3 ) },| &&
                 |"ProductionPlant":{ js( it-Plant ) },| &&
                 |"MaterialByCustomer":{ js( it-Sku ) },| &&
                 |"to_PricingElement":[{ lv_conds }]\}|.
    ENDLOOP.

*    split is_order-CustDefAddress1 at ',' into data(lv_str1) data(lv_str2) data(lv_str3).

      ME->split(
    EXPORTING
      iv_address = is_order-CustDefAddress1
*      iv_city    =
    RECEIVING
      rs_addr    = DATA(LV_ADDRESS)
  ).

    " ---- One-time customer partners with document addresses ------------------------------
    DATA(lv_addr_soldto) = address( iv_name    = is_order-CustDefName
                                    iv_street  = LV_ADDRESS-street_name "is_order-CustDefAddress1
                                    iv_street2  = LV_ADDRESS-street_suffix2 "is_order-CustDefAddress1
                                    iv_street3  = LV_ADDRESS-street_suffix3  "is_order-CustDefAddress1
                                    iv_street4  = LV_ADDRESS-street_suffix4  "is_order-CustDefAddress1
                                    iv_street5  = LV_ADDRESS-street_suffix5  "is_order-CustDefAddress1
                                    iv_city    = is_order-CustDefCity
                                    iv_zip     = is_order-CustDefZip
                                    iv_region  = is_order-CustDefProvinceCode
                                    iv_country = is_order-CustDefCountryCode
                                    iv_phone   = COND string( WHEN is_order-CustDefPhone IS NOT INITIAL
                                                              THEN is_order-CustDefPhone
                                                              ELSE is_order-CustomerPhone )
                                    iv_email   = is_order-CustomerEmail ).
    CLEAR LV_ADDRESS.
      ME->split(
    EXPORTING
      iv_address = is_order-CustDefAddress1
*      iv_city    =
    RECEIVING
      rs_addr    = LV_ADDRESS
  ).
    DATA(lv_addr_billto) = address( iv_name    = is_order-BillingName
                                    iv_street  = LV_ADDRESS-street_name "is_order-CustDefAddress1
                                    iv_street2  = LV_ADDRESS-street_suffix2 "is_order-CustDefAddress1
                                    iv_street3  = LV_ADDRESS-street_suffix3  "is_order-CustDefAddress1
                                    iv_street4  = LV_ADDRESS-street_suffix4  "is_order-CustDefAddress1
                                    iv_street5  = LV_ADDRESS-street_suffix5  "is_order-CustDefAddress1
*                                    iv_street  = is_order-BillingAddress1
                                    iv_city    = is_order-BillingCity
                                    iv_zip     = is_order-BillingZip
                                    iv_region  = is_order-BillingProvinceCode
                                    iv_country = is_order-BillingCountryCode
                                    iv_phone   = is_order-BillingPhone
                                    iv_email   = is_order-CustomerEmail ).

    DATA(lv_partners) =
      |\{"PartnerFunction":{ js( gc_pf_soldto ) },"Customer":{ js( is_order-SoldToParty ) },| &&
      |"to_Address":[{ lv_addr_soldto }]\},| &&
      |\{"PartnerFunction":{ js( gc_pf_billto ) },"Customer":{ js( is_order-SoldToParty ) },| &&
      |"to_Address":[{ lv_addr_billto }]\}|.

    " ---- Header pricing: ZSHI shipping ----------------------------------------------------
    DATA(lv_hdr_conds) = ``.
    IF CONV decfloat34( is_order-TotalShippingAmount ) <> 0.
      lv_hdr_conds = |\{"ConditionType":{ js( gc_cond_shi ) },| &&
                     |"ConditionRateValue":{ num( CONV decfloat34( is_order-TotalShippingAmount ) ) }\}|.
    ENDIF.

*** CUSTOM CODE ADDED ****
    DATA LV_DATE_STR  TYPE STRING.
    LV_DATE_STR = is_order-CreatedAt.
convert_timestamp( EXPORTING iv_text = LV_DATE_STR
                   IMPORTING ev_date = DATA(lv_d) ev_time = DATA(lv_t) ev_timestamp = DATA(lv_ts) ).
*** CUSTOM CODE ADDED ****
    " ---- Header ----------------------------------------------------------------------
    rv_json =
      |\{"SalesOrderType":{ js( is_order-SalesOrderType ) },| &&
      |"SalesOrganization":{ js( is_order-SalesOrganization ) },| &&
      |"DistributionChannel":{ js( is_order-DistributionChannel ) },| &&
      |"OrganizationDivision":{ js( is_order-Division ) },| &&
      |"SoldToParty":{ js( is_order-SoldToParty ) },| &&
      |"PurchaseOrderByCustomer":{ js( is_order-ShopifyOrderId ) },| &&
      |"CustomerPurchaseOrderDate": "{ lv_d }T{ lv_t }",| &&
      |"to_Partner":[{ lv_partners }],| &&
      |"to_PricingElement":[{ lv_hdr_conds }],| &&
      |"to_Item":[{ lv_items }]\}|.

          clear:LV_ADDRESS.
  ENDMETHOD.


  METHOD address.
    " A_SalesOrderPartnerAddress fields. Name is cut to 40 chars (OrganizationName1 length).
    " Region must be the SAP region code; Shopify province codes may differ (see README).
    DATA(lv_name) = CONV string( iv_name ).
    IF strlen( lv_name ) > 40.
      lv_name = lv_name(40).
    ENDIF.
    rv_json = |\{"OrganizationName1":{ js( lv_name ) },| &&
              |"StreetName":{ js( iv_street ) },| &&
              |"StreetPrefixName1":{ js( iv_street2 ) },| &&
              |"StreetPrefixName2":{ js( iv_street3 ) },| &&
              |"StreetSuffixName1":{ js( iv_street4 ) },| &&
              |"StreetSuffixName2":{ js( iv_street5 ) },| &&
              |"CityName":{ js( iv_city ) },| &&
              |"PostalCode":{ js( iv_zip ) },| &&
              |"Region":{ js( iv_region ) },| &&
              |"Country":{ js( iv_country ) },| &&
              |"PhoneNumber":{ js( iv_phone ) },| &&
              |"EmailAddress":{ js( iv_email ) }\}|.
  ENDMETHOD.


  METHOD js.
    rv_val = |"{ escape( val = condense( CONV string( iv_value ) ) format = cl_abap_format=>e_json_string ) }"|.
  ENDMETHOD.


  METHOD num.
    rv_val = |"{ iv_value DECIMALS = iv_decimals }"|.
  ENDMETHOD.

METHOD convert_timestamp.
  CLEAR: ev_date, ev_time, ev_timestamp.
  DATA(lv_in) = condense( iv_text ).
  CHECK strlen( lv_in ) >= 19.

  " 2026-12-16 07:46:22 -> 20261216 / 074622
  ev_date = lv_in(4) && '-' && lv_in+5(2) && '-' && lv_in+8(2).
  ev_time = lv_in+11(2) && ':' && lv_in+14(2) && ':' && lv_in+17(2).

  " Validate the date
*  TRY.
*      cl_abap_datfm=>conv_date_int_to_ext( im_datint = ev_date ).
*    CATCH cx_abap_datfm.
*      CLEAR: ev_date, ev_time. RETURN.
*  ENDTRY.

  " Combine into a timestamp (value treated as UTC)
*  ev_timestamp = CONV timestampl( ev_date && ev_time ).
ENDMETHOD.
METHOD split.
    DATA lt_lines TYPE string_table.
    DATA(lv_text) = condense( iv_address ).

    " Remove trailing city if it is already sent in CityName
    IF iv_city IS NOT INITIAL.
      lv_text = replace( val   = lv_text
                         regex = |[ ,]*{ escape( val = condense( iv_city ) format = cl_abap_format=>e_regex ) }\\s*$|
                         with  = ``
                         case  = abap_false ).
    ENDIF.

    DATA(lt_limits) = VALUE ty_limits( ( 20 ) ( 20 ) ( 20 ) ( 20 ) ( 20 ) ).

    LOOP AT lt_limits INTO DATA(lv_max).
      lv_text = condense( replace( val = lv_text regex = `^[ ,]+` with = `` ) ).
      IF lv_text IS INITIAL.
        EXIT.
      ENDIF.

      DATA lv_line TYPE string.
      IF strlen( lv_text ) <= lv_max.
        lv_line = lv_text.
        CLEAR lv_text.
      ELSE.
        DATA(lv_head) = substring( val = lv_text len = lv_max + 1 ).
        DATA(lv_cut)  = find( val = lv_head sub = `,` occ = -1 ).   " last comma
        IF lv_cut < lv_max / 2.                                     " too early -> use last space
          lv_cut = find( val = lv_head sub = ` ` occ = -1 ).
        ENDIF.
        IF lv_cut <= 0.                                             " one long word -> hard cut
          lv_cut = lv_max.
        ENDIF.
        lv_line = substring( val = lv_text len = lv_cut ).
        lv_text = substring( val = lv_text off = lv_cut ).
      ENDIF.

      APPEND condense( replace( val = lv_line regex = `[ ,]+$` with = `` ) ) TO lt_lines.
    ENDLOOP.

    rs_addr-street_name    = VALUE #( lt_lines[ 1 ] OPTIONAL ).
    rs_addr-street_suffix2 = VALUE #( lt_lines[ 2 ] OPTIONAL ).
    rs_addr-street_suffix3 = VALUE #( lt_lines[ 3 ] OPTIONAL ).
    rs_addr-street_suffix4 = VALUE #( lt_lines[ 4 ] OPTIONAL ).
    rs_addr-street_suffix5 = VALUE #( lt_lines[ 5 ] OPTIONAL ).
    rs_addr-overflow       = lv_text.
  ENDMETHOD.
ENDCLASS.
