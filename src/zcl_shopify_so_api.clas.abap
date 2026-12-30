"! Creates / changes / deletes sales orders in the same S/4HANA Cloud system through the released
"! OData V2 API API_SALES_ORDER_SRV (communication scenario SAP_COM_0109).
"!   create_sales_order       : CreateOrder - deep insert (header + one-time customer partners with
"!                              document addresses + items + pricing conditions)
"!   update_partner_addresses : UpdateOrder - overwrite name / address / phone of SP and BP
"!   delete_sales_order       : DeleteOrder - delete the sales order
"! Outbound arrangement: ZSHOPIFY_MAPPING / ZSHOP_SO_API_REST.
"! 21.12: added update_partner_addresses, delete_sales_order, send, api_error,
"!        partner_address_json; bill-to now uses BillingAddress1 (was CustDefAddress1).
"! 29.12: [UPDATE-API] update_partner_addresses: optional it_partners (only these partner
"!        functions, default SP + BP) and et_done (partner functions SAP really changed),
"!        so the updateOrder action knows what to store when one partner fails.
CLASS zcl_shopify_so_api DEFINITION PUBLIC FINAL CREATE PUBLIC.

  PUBLIC SECTION.
    TYPES ty_header TYPE zi_shopify_hdr_mapping.
    TYPES tt_items  TYPE STANDARD TABLE OF zi_shopify_item_mapping WITH EMPTY KEY.

    "! CreateOrder: returns the new sales order number, or an error text
    METHODS create_sales_order
      IMPORTING is_order       TYPE ty_header
                it_items       TYPE tt_items
      EXPORTING ev_sales_order TYPE string
                ev_error       TYPE string.

    "! UpdateOrder: overwrite the document address of sold-to (SP) and bill-to (BP)
    "! with the name / address / phone / email of this Shopify message
    METHODS update_partner_addresses
      IMPORTING iv_sales_order TYPE clike
                is_order       TYPE ty_header
                it_partners    TYPE string_table OPTIONAL   " [UPDATE-API] e.g. SP only; empty = SP + BP
      EXPORTING ev_error       TYPE string
                et_done        TYPE string_table.           " [UPDATE-API] partners changed in SAP

    "! DeleteOrder: delete the sales order
    METHODS delete_sales_order
      IMPORTING iv_sales_order TYPE clike
      EXPORTING ev_error       TYPE string.

    METHODS reject_sales_order_items

      IMPORTING iv_sales_order TYPE clike

                iv_reason      TYPE clike

      EXPORTING ev_total       TYPE i          " open items found

                ev_rejected    TYPE i          " items rejected by this call

                ev_error       TYPE string.

    CLASS-METHODS convert_timestamp
      IMPORTING iv_text      TYPE string
      EXPORTING ev_date      TYPE char10
                ev_time      TYPE char10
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
      IMPORTING iv_address     TYPE char255
                iv_city        TYPE string OPTIONAL
      RETURNING VALUE(rs_addr) TYPE ty_addr.

  PRIVATE SECTION.
    CONSTANTS:
      gc_service_root TYPE string VALUE `/sap/opu/odata/sap/API_SALES_ORDER_SRV/`,
      gc_entity_set   TYPE string VALUE `/sap/opu/odata/sap/API_SALES_ORDER_SRV/A_SalesOrder`,
      " Partner functions as the API expects them (EN external codes): SP = sold-to (AG), BP = bill-to (RE)
      gc_pf_soldto    TYPE string VALUE `SP`,
      gc_pf_billto    TYPE string VALUE `BP`,
      gc_cond_sel     TYPE string VALUE `ZSEL`,
      gc_cond_dis     TYPE string VALUE `ZDIS`,
      gc_cond_shi     TYPE string VALUE `ZSHI`.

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
                iv_street2     TYPE clike
                iv_street3     TYPE clike
                iv_street4     TYPE clike
                iv_street5     TYPE clike
                iv_city        TYPE clike
                iv_zip         TYPE clike
                iv_region      TYPE clike
                iv_country     TYPE clike
                iv_phone       TYPE clike
                iv_email       TYPE clike
      RETURNING VALUE(rv_json) TYPE string.

    "! Address JSON for one partner: SP <- customer default address, BP <- billing address
    METHODS partner_address_json
      IMPORTING iv_pf          TYPE string
                is_order       TYPE ty_header
      RETURNING VALUE(rv_json) TYPE string.

    "! One API call with CSRF token. iv_method = GET / POST / PATCH / DELETE
    METHODS send
      IMPORTING iv_method TYPE string
                iv_path   TYPE string
                iv_body   TYPE string OPTIONAL
      EXPORTING ev_code   TYPE i
                ev_body   TYPE string
      RAISING   cx_http_dest_provider_error cx_web_http_client_error cx_web_message_error.

    "! Error text from an OData error body
    METHODS api_error
      IMPORTING iv_code        TYPE i
                iv_body        TYPE string
      RETURNING VALUE(rv_text) TYPE string.
ENDCLASS.



CLASS zcl_shopify_so_api IMPLEMENTATION.

  METHOD create_sales_order.
    CLEAR: ev_sales_order, ev_error.
    DATA lv_code TYPE i.
    DATA lv_body TYPE string.

    TRY.
        send( EXPORTING iv_method = `POST`
                        iv_path   = gc_entity_set
                        iv_body   = build_payload( is_order = is_order it_items = it_items )
              IMPORTING ev_code   = lv_code
                        ev_body   = lv_body ).

        IF lv_code = 201.
          FIND FIRST OCCURRENCE OF PCRE `"SalesOrder"\s*:\s*"(\d+)"` IN lv_body SUBMATCHES ev_sales_order.
          IF ev_sales_order IS INITIAL.
            ev_error = `Sales order created, but its number was not found in the response`.
          ENDIF.
        ELSE.
          ev_error = api_error( iv_code = lv_code iv_body = lv_body ).
        ENDIF.

      CATCH cx_http_dest_provider_error cx_web_http_client_error cx_web_message_error INTO DATA(lx).
        ev_error = |API call failed: { lx->get_text( ) }|.
    ENDTRY.
  ENDMETHOD.


  METHOD update_partner_addresses.
    CLEAR: ev_error, et_done.
    DATA(lv_so) = condense( CONV string( iv_sales_order ) ).
    DATA lt_pf   TYPE string_table.
    DATA lv_uri  TYPE string.
    DATA lv_code TYPE i.
    DATA lv_body TYPE string.
    " [UPDATE-API] sold-to first, then bill-to; only the requested ones
    lt_pf = COND #( WHEN it_partners IS INITIAL THEN VALUE #( ( gc_pf_soldto ) ( gc_pf_billto ) )
                    ELSE it_partners ).

    TRY.
        LOOP AT lt_pf INTO DATA(lv_pf).
          " a) Read the partner's document address to get its exact URI (key)
          send( EXPORTING iv_method = `GET`
                          iv_path   = |{ gc_service_root }A_SalesOrderHeaderPartner(SalesOrder='{ lv_so }',PartnerFunction='{ lv_pf }')/to_Address|
                IMPORTING ev_code   = lv_code
                          ev_body   = lv_body ).
          IF lv_code <> 200.
            ev_error = |Partner { lv_pf }: { api_error( iv_code = lv_code iv_body = lv_body ) }|.
            RETURN.
          ENDIF.

          CLEAR lv_uri.
          FIND FIRST OCCURRENCE OF PCRE `"uri"\s*:\s*"[^"]*(/sap/opu/odata/sap/API_SALES_ORDER_SRV/A_SalesOrderPartnerAddress[^"]*)"`
            IN lv_body SUBMATCHES lv_uri.
          IF lv_uri IS INITIAL.
            ev_error = |Partner { lv_pf } of SO { lv_so } has no document address (not a one-time customer?)|.
            RETURN.
          ENDIF.

          " b) Overwrite it
          send( EXPORTING iv_method = `PATCH`
                          iv_path   = lv_uri
                          iv_body   = partner_address_json( iv_pf = lv_pf is_order = is_order )
                IMPORTING ev_code   = lv_code
                          ev_body   = lv_body ).
          IF lv_code <> 204 AND lv_code <> 200.
            ev_error = |Partner { lv_pf }: { api_error( iv_code = lv_code iv_body = lv_body ) }|.
            RETURN.
          ENDIF.
          APPEND lv_pf TO et_done.                          " [UPDATE-API] saved in SAP
        ENDLOOP.

      CATCH cx_http_dest_provider_error cx_web_http_client_error cx_web_message_error INTO DATA(lx).
        ev_error = |API call failed: { lx->get_text( ) }|.
    ENDTRY.
  ENDMETHOD.


  METHOD delete_sales_order.
    CLEAR ev_error.
    DATA lv_code TYPE i.
    DATA lv_body TYPE string.
    DATA(lv_so) = condense( CONV string( iv_sales_order ) ).

    TRY.
        send( EXPORTING iv_method = `DELETE`
                        iv_path   = |{ gc_service_root }A_SalesOrder('{ lv_so }')|
              IMPORTING ev_code   = lv_code
                        ev_body   = lv_body ).
        IF lv_code <> 204 AND lv_code <> 200.
          ev_error = api_error( iv_code = lv_code iv_body = lv_body ).
        ENDIF.
      CATCH cx_http_dest_provider_error cx_web_http_client_error cx_web_message_error INTO DATA(lx).
        ev_error = |API call failed: { lx->get_text( ) }|.
    ENDTRY.
  ENDMETHOD.

METHOD reject_sales_order_items.

TYPES: BEGIN OF ty_item,

salesorderitem          TYPE string,

salesdocumentrjcnreason TYPE string,

END OF ty_item,

tt_item TYPE STANDARD TABLE OF ty_item WITH EMPTY KEY,

BEGIN OF ty_d,

results TYPE tt_item,

END OF ty_d,

BEGIN OF ty_resp,

d TYPE ty_d,

END OF ty_resp.

DATA ls_resp TYPE ty_resp.

DATA lv_code TYPE i.

DATA lv_body TYPE string.

DATA lt_err  TYPE string_table.

CLEAR: ev_total, ev_rejected, ev_error.

DATA(lv_so) = condense( CONV string( iv_sales_order ) ).

SHIFT lv_so LEFT DELETING LEADING '0'.          " API key without leading zeros

TRY.

" a) Items with their current rejection reason

send( EXPORTING iv_method = `GET`

iv_path   = |{ gc_service_root }A_SalesOrder('{ lv_so }')/to_Item| &&

|?$select=SalesOrderItem,SalesDocumentRjcnReason&$format=json|

IMPORTING ev_code   = lv_code

ev_body   = lv_body ).

IF lv_code <> 200.

ev_error = |Items of SO { lv_so } could not be read: { api_error( iv_code = lv_code iv_body = lv_body ) }|.

RETURN.

ENDIF.

/ui2/cl_json=>deserialize( EXPORTING json = lv_body

CHANGING  data = ls_resp ).

" b) Reject every item that has no rejection reason yet

LOOP AT ls_resp-d-results INTO DATA(ls_item) WHERE salesdocumentrjcnreason IS INITIAL.

ev_total = ev_total + 1.

send( EXPORTING iv_method = `PATCH`

iv_path   = |{ gc_service_root }A_SalesOrderItem(SalesOrder='{ lv_so }',SalesOrderItem='{ ls_item-salesorderitem }')|

iv_body   = |\{"SalesDocumentRjcnReason":"{ condense( CONV string( iv_reason ) ) }"\}|

IMPORTING ev_code   = lv_code

ev_body   = lv_body ).

IF lv_code = 204 OR lv_code = 200.

ev_rejected = ev_rejected + 1.

ELSE.

APPEND |item { ls_item-salesorderitem }: { api_error( iv_code = lv_code iv_body = lv_body ) }| TO lt_err.

ENDIF.

ENDLOOP.

IF lt_err IS NOT INITIAL.

ev_error = |{ ev_rejected } of { ev_total } item(s) rejected; | && concat_lines_of( table = lt_err sep = `; ` ).

ENDIF.

CATCH cx_http_dest_provider_error cx_web_http_client_error cx_web_message_error INTO DATA(lx).

ev_error = |API call failed: { lx->get_text( ) }|.

ENDTRY.

ENDMETHOD.

  METHOD send.
    CLEAR: ev_code, ev_body.
    DATA(lo_dest) = cl_http_destination_provider=>create_by_comm_arrangement(
                      comm_scenario = 'ZSHOPIFY_MAPPING'          " custom outbound scenario
                      service_id    = 'ZSHOP_SO_API_REST' ).      " outbound service (ADT adds _REST)
    DATA(lo_client) = cl_web_http_client_manager=>create_by_http_destination( lo_dest ).
    DATA(lo_req)    = lo_client->get_http_request( ).

    " 1. CSRF token (same client instance keeps the session cookie)
    lo_req->set_uri_path( i_uri_path = gc_service_root ).
    lo_req->set_header_field( i_name = 'x-csrf-token' i_value = 'fetch' ).
    lo_req->set_header_field( i_name = 'Accept'       i_value = 'application/json' ).
    DATA(lo_resp) = lo_client->execute( if_web_http_client=>get ).
    lo_req->set_header_field( i_name = 'x-csrf-token' i_value = lo_resp->get_header_field( 'x-csrf-token' ) ).

    " 2. Actual call
    lo_req->set_uri_path( i_uri_path = iv_path ).
    IF iv_method = `PATCH` OR iv_method = `DELETE`.
      lo_req->set_header_field( i_name = 'If-Match' i_value = '*' ).   " API uses ETags
    ENDIF.
    IF iv_body IS NOT INITIAL.
      lo_req->set_header_field( i_name = 'Content-Type' i_value = 'application/json' ).
      lo_req->set_text( iv_body ).
    ENDIF.

    lo_resp = lo_client->execute( SWITCH #( iv_method
                                    WHEN `GET`    THEN if_web_http_client=>get
                                    WHEN `PATCH`  THEN if_web_http_client=>patch
                                    WHEN `DELETE` THEN if_web_http_client=>delete
                                    ELSE               if_web_http_client=>post ) ).
    ev_code = lo_resp->get_status( )-code.
    ev_body = lo_resp->get_text( ).
    lo_client->close( ).
  ENDMETHOD.


  METHOD api_error.
    FIND FIRST OCCURRENCE OF PCRE `"value"\s*:\s*"([^"]*)"` IN iv_body SUBMATCHES rv_text.
    IF rv_text IS INITIAL.
      rv_text = substring( val = iv_body len = nmin( val1 = 200 val2 = strlen( iv_body ) ) ).
    ENDIF.
    rv_text = |API error { iv_code }: { rv_text }|.
  ENDMETHOD.


  METHOD build_payload.
    " ---- Items with ZSEL / ZDIS -------------------------------------------------------
    DATA(lv_items) = ``.
    LOOP AT it_items INTO DATA(it).
      DATA(lv_conds) = |\{"ConditionType":{ js( gc_cond_sel ) },| &&
                       |"ConditionRateValue":{ num( CONV decfloat34( it-CurrentTotalPrice ) ) }\}|.
      IF CONV decfloat34( it-CurrentTotalDiscounts ) <> 0.
        lv_conds = lv_conds &&
                   |,\{"ConditionType":{ js( gc_cond_dis ) },| &&
                   |"ConditionRateValue":{ num( CONV decfloat34( it-CurrentTotalDiscounts ) ) }\}|.
      ENDIF.

      lv_items = lv_items && COND string( WHEN lv_items IS NOT INITIAL THEN `,` ) &&
                 |\{"Material":{ js( it-Product ) },| &&
                 |"RequestedQuantity":{ num( iv_value = CONV decfloat34( it-LineItemQuantity ) iv_decimals = 3 ) },| &&
                 |"ProductionPlant":{ js( it-Plant ) },| &&
                 |"MaterialByCustomer":{ js( it-Sku ) },| &&
                 |"to_PricingElement":[{ lv_conds }]\}|.
    ENDLOOP.

    " ---- One-time customer partners with document addresses ------------------------------
    "      SP <- customer default address, BP <- billing address (fixed 21.12)
    DATA(lv_partners) =
      |\{"PartnerFunction":{ js( gc_pf_soldto ) },"Customer":{ js( is_order-SoldToParty ) },| &&
      |"to_Address":[{ partner_address_json( iv_pf = gc_pf_soldto is_order = is_order ) }]\},| &&
      |\{"PartnerFunction":{ js( gc_pf_billto ) },"Customer":{ js( is_order-SoldToParty ) },| &&
      |"to_Address":[{ partner_address_json( iv_pf = gc_pf_billto is_order = is_order ) }]\}|.

    " ---- Header pricing: ZSHI shipping ----------------------------------------------------
    DATA(lv_hdr_conds) = ``.
    IF CONV decfloat34( is_order-TotalShippingAmount ) <> 0.
      lv_hdr_conds = |\{"ConditionType":{ js( gc_cond_shi ) },| &&
                     |"ConditionRateValue":{ num( CONV decfloat34( is_order-TotalShippingAmount ) ) }\}|.
    ENDIF.

*** CUSTOM CODE ADDED ****
    DATA lv_date_str TYPE string.
    lv_date_str = is_order-CreatedAt.
    convert_timestamp( EXPORTING iv_text      = lv_date_str
                       IMPORTING ev_date      = DATA(lv_d)
                                 ev_time      = DATA(lv_t)
                                 ev_timestamp = DATA(lv_ts) ).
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
  ENDMETHOD.


  METHOD partner_address_json.
    DATA ls_addr TYPE ty_addr.
    IF iv_pf = gc_pf_soldto.
      ls_addr = split( iv_address = is_order-CustDefAddress1 ).
      rv_json = address( iv_name    = is_order-CustDefName
                         iv_street  = ls_addr-street_name
                         iv_street2 = ls_addr-street_suffix2
                         iv_street3 = ls_addr-street_suffix3
                         iv_street4 = ls_addr-street_suffix4
                         iv_street5 = ls_addr-street_suffix5
                         iv_city    = is_order-CustDefCity
                         iv_zip     = is_order-CustDefZip
                         iv_region  = is_order-CustDefProvinceCode
                         iv_country = is_order-CustDefCountryCode
                         iv_phone   = COND string( WHEN is_order-CustDefPhone IS NOT INITIAL
                                                   THEN is_order-CustDefPhone
                                                   ELSE is_order-CustomerPhone )
                         iv_email   = is_order-CustomerEmail ).
    ELSE.
      ls_addr = split( iv_address = is_order-BillingAddress1 ).
      rv_json = address( iv_name    = is_order-BillingName
                         iv_street  = ls_addr-street_name
                         iv_street2 = ls_addr-street_suffix2
                         iv_street3 = ls_addr-street_suffix3
                         iv_street4 = ls_addr-street_suffix4
                         iv_street5 = ls_addr-street_suffix5
                         iv_city    = is_order-BillingCity
                         iv_zip     = is_order-BillingZip
                         iv_region  = is_order-BillingProvinceCode
                         iv_country = is_order-BillingCountryCode
                         iv_phone   = is_order-BillingPhone
                         iv_email   = is_order-CustomerEmail ).
    ENDIF.
  ENDMETHOD.


  METHOD address.
    " A_SalesOrderPartnerAddress fields. Name is cut to 40 chars (OrganizationName1 length).
    " Region must be the SAP region code; Shopify province codes may differ.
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

    " 2026-12-16 07:46:22 -> 2026-12-16 / 07:46:22
    ev_date = lv_in(4) && '-' && lv_in+5(2) && '-' && lv_in+8(2).
    ev_time = lv_in+11(2) && ':' && lv_in+14(2) && ':' && lv_in+17(2).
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


