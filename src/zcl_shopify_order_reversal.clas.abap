" =====================================================================================
" ZCL_SHOPIFY_ORDER_REVERSAL - full source (your class, 3 changes marked [FIX]):
"   [FIX 1] gc_rejection_reason = '70' (Rejected by Customer) and moved to the PUBLIC SECTION,
"           so the RAP Local Types read it from here: one place for the reason code.
"   [FIX 2] check_cancel_requested: zshopify_order stores the SO without leading zeros (67),
"           the method got 0000000067 -> never found the CancelOrder row. Now compares both,
"           and finds the CancelOrder row through the Shopify ID of any row with that SO.
"   [FIX 3] comment only: COMMIT ENTITIES in short_close_sales_order is fine where this class
"           is used now (bgPF uncontrolled operation, ADT console). Never call this class
"           directly from a RAP action, determination or saver.
" =====================================================================================
CLASS zcl_shopify_order_reversal DEFINITION
  PUBLIC FINAL CREATE PUBLIC.

  PUBLIC SECTION.
    INTERFACES if_oo_adt_classrun .
    TYPES: BEGIN OF ty_result,
             success TYPE abap_boolean,
             message TYPE string,
           END OF ty_result.

    " [FIX 1] rejection reason for every cancel / short close. Change it ONLY here.
    CONSTANTS gc_rejection_reason TYPE i_salesorderitem-salesdocumentrjcnreason VALUE '70'.

    "! Cancels every active billing document of the sales order,
    "! then calls cancel_delivery (which then short closes the order)
    METHODS cancel_invoice
      IMPORTING iv_sales_order   TYPE i_salesorder-salesorder
      RETURNING VALUE(rs_result) TYPE ty_result.

    "! Reverses goods issue and deletes every delivery of the sales order,
    "! then calls short_close_sales_order
    METHODS cancel_delivery
      IMPORTING iv_sales_order   TYPE i_salesorder-salesorder
      RETURNING VALUE(rs_result) TYPE ty_result.

    METHODS short_close_sales_order
      IMPORTING iv_sales_order   TYPE i_salesorder-salesorder
      RETURNING VALUE(rs_result) TYPE ty_result.

  PRIVATE SECTION.
    TYPES ty_sales_orders TYPE STANDARD TABLE OF i_salesorder-salesorder
                          WITH EMPTY KEY.
    TYPES ty_billing_docs TYPE STANDARD TABLE OF i_billingdocument-billingdocument
                          WITH EMPTY KEY.
    TYPES ty_deliveries   TYPE STANDARD TABLE OF i_deliverydocument-deliverydocument
                          WITH EMPTY KEY.

    CONSTANTS:
      gc_method_cancel    TYPE zshopify_order-method VALUE 'CancelOrder',
      gc_billing_api      TYPE string VALUE '/sap/opu/odata/sap/API_BILLING_DOCUMENT_SRV',
      gc_delivery_api     TYPE string VALUE '/sap/opu/odata/sap/API_OUTBOUND_DELIVERY_SRV;v=2'.

    METHODS cancel_one_invoice
      IMPORTING iv_billing_document TYPE i_billingdocument-billingdocument
      RETURNING VALUE(rs_result)    TYPE ty_result.

    METHODS cancel_one_delivery
      IMPORTING iv_delivery_document TYPE i_deliverydocument-deliverydocument
      RETURNING VALUE(rs_result)     TYPE ty_result.

    "! Returns an error text; initial = every order has a cancel request
    METHODS check_cancel_requested
      IMPORTING it_sales_orders TYPE ty_sales_orders
      RETURNING VALUE(rv_error) TYPE string.

    "! Reads CSRF token + ETag, then runs the action. Initial = success
    METHODS call_api
      IMPORTING iv_method       LIKE if_web_http_client=>post
                iv_read_path    TYPE string
                iv_action_path  TYPE string
                iv_with_etag    TYPE abap_boolean DEFAULT abap_true
      RETURNING VALUE(rv_error) TYPE string.

    METHODS get_api_error
      IMPORTING io_response     TYPE REF TO if_web_http_response
      RETURNING VALUE(rv_error) TYPE string.
ENDCLASS.


CLASS zcl_shopify_order_reversal IMPLEMENTATION.

  METHOD if_oo_adt_classrun~main.
    " TODO: sales order to reverse
    DATA(lv_sales_order) = CONV i_salesorder-salesorder( '0000000000' ).

    " Invoice -> delivery -> short close (each step calls the next)
    DATA(ls_result) = cancel_invoice( lv_sales_order ).
    out->write( |Success: { ls_result-success }| ).
    out->write( |Message: { ls_result-message }| ).
  ENDMETHOD.


  METHOD cancel_invoice.
    DATA lt_invoices TYPE ty_billing_docs.
    DATA lt_messages TYPE string_table.

    DATA(lv_order) = iv_sales_order.
    lv_order = |{ lv_order ALPHA = IN }|.
    DATA(lv_ext) = condense( |{ lv_order ALPHA = OUT }| ).

    " Follow-on billing documents that are active and not cancellations themselves
    SELECT DISTINCT item~BillingDocument
      FROM I_BillingDocumentItem AS item
      INNER JOIN I_BillingDocument AS head
        ON head~BillingDocument = item~BillingDocument
      WHERE item~SalesDocument              = @lv_order
        AND head~BillingDocumentIsCancelled = ''
        AND head~CancelledBillingDocument   = ''
      INTO TABLE @lt_invoices.

    IF lt_invoices IS INITIAL.
      APPEND |Sales order { lv_ext }: no active invoice to cancel.| TO lt_messages.
    ENDIF.

    LOOP AT lt_invoices INTO DATA(lv_invoice).
      DATA(ls_one) = cancel_one_invoice( lv_invoice ).
      APPEND ls_one-message TO lt_messages.
      IF ls_one-success = abap_false.
        " Stop: deliveries cannot be removed while an invoice is active
        rs_result = VALUE #( success = abap_false
                             message = concat_lines_of( table = lt_messages sep = ` ` ) ).
        RETURN.
      ENDIF.
    ENDLOOP.

    " Next step: deliveries (which then short closes the sales order)
    DATA(ls_next) = cancel_delivery( iv_sales_order ).
    APPEND ls_next-message TO lt_messages.

    rs_result = VALUE #( success = ls_next-success
                         message = concat_lines_of( table = lt_messages sep = ` ` ) ).
  ENDMETHOD.


  METHOD cancel_delivery.
    DATA lt_deliveries TYPE ty_deliveries.
    DATA lt_messages   TYPE string_table.

    DATA(lv_order) = iv_sales_order.
    lv_order = |{ lv_order ALPHA = IN }|.
    DATA(lv_ext) = condense( |{ lv_order ALPHA = OUT }| ).

    " Follow-on deliveries that still exist
    SELECT DISTINCT DeliveryDocument
      FROM I_DeliveryDocumentItem
      WHERE ReferenceSDDocument         = @lv_order
        AND ReferenceSDDocumentCategory = 'C'
      INTO TABLE @lt_deliveries.

    IF lt_deliveries IS INITIAL.
      APPEND |Sales order { lv_ext }: no delivery to cancel.| TO lt_messages.
    ENDIF.

    LOOP AT lt_deliveries INTO DATA(lv_delivery).
      DATA(ls_one) = cancel_one_delivery( lv_delivery ).
      APPEND ls_one-message TO lt_messages.
      IF ls_one-success = abap_false.
        " Stop: the sales order cannot be closed while a delivery exists
        rs_result = VALUE #( success = abap_false
                             message = concat_lines_of( table = lt_messages sep = ` ` ) ).
        RETURN.
      ENDIF.
    ENDLOOP.

    " Next step: short close the sales order
    DATA(ls_next) = short_close_sales_order( iv_sales_order ).
    APPEND ls_next-message TO lt_messages.

    rs_result = VALUE #( success = ls_next-success
                         message = concat_lines_of( table = lt_messages sep = ` ` ) ).
  ENDMETHOD.


  METHOD cancel_one_invoice.
    DATA lt_orders TYPE ty_sales_orders.

    DATA(lv_invoice) = iv_billing_document.
    lv_invoice = |{ lv_invoice ALPHA = IN }|.
    DATA(lv_ext) = |{ lv_invoice ALPHA = OUT }|.
    " OData key keeps the padding, spaces URL-encoded
    DATA(lv_key) = replace( val = lv_ext sub = ` ` with = `%20` occ = 0 ).
    lv_ext = condense( lv_ext ).

    SELECT SINGLE FROM I_BillingDocument
      FIELDS BillingDocumentIsCancelled, CancelledBillingDocument
      WHERE BillingDocument = @lv_invoice
      INTO @DATA(ls_invoice).
    IF sy-subrc <> 0.
      rs_result-message = |Invoice { lv_ext } not found.|.
      RETURN.
    ENDIF.

    IF ls_invoice-CancelledBillingDocument IS NOT INITIAL.
      rs_result-message = |{ lv_ext } is itself a cancellation document. Not cancelled.|.
      RETURN.
    ENDIF.

    " Staging check on every sales order in the invoice
    SELECT DISTINCT SalesDocument
      FROM I_BillingDocumentItem
      WHERE BillingDocument = @lv_invoice
        AND SalesDocument  <> ''
      INTO TABLE @lt_orders.

    DATA(lv_error) = check_cancel_requested( lt_orders ).
    IF lv_error IS NOT INITIAL.
      rs_result-message = |Invoice { lv_ext } not cancelled: { lv_error }|.
      RETURN.
    ENDIF.

    IF ls_invoice-BillingDocumentIsCancelled = abap_true.
      rs_result = VALUE #( success = abap_true
                           message = |Invoice { lv_ext } was already cancelled.| ).
      RETURN.
    ENDIF.

    lv_error = call_api(
      iv_method      = if_web_http_client=>post
      iv_read_path   = |{ gc_billing_api }/A_BillingDocument('{ lv_key }')| &&
                       |?$select=BillingDocument,LastChangeDateTime|
      iv_action_path = |{ gc_billing_api }/Cancel?BillingDocument='{ lv_key }'| ).
    IF lv_error IS NOT INITIAL.
      rs_result-message = |Invoice { lv_ext } not cancelled: { lv_error }|.
      RETURN.
    ENDIF.

    " Do not rely on the HTTP status alone
    SELECT SINGLE FROM I_BillingDocument
      FIELDS BillingDocumentIsCancelled
      WHERE BillingDocument = @lv_invoice
      INTO @DATA(lv_cancelled).

    IF lv_cancelled = abap_true.
      rs_result = VALUE #( success = abap_true
                           message = |Invoice { lv_ext } cancelled successfully.| ).
    ELSE.
      rs_result-message = |Cancellation of invoice { lv_ext } was sent but is not confirmed. Check the invoice.|.
    ENDIF.
  ENDMETHOD.


  METHOD cancel_one_delivery.
    DATA lt_orders TYPE ty_sales_orders.

    DATA(lv_delivery) = iv_delivery_document.
    lv_delivery = |{ lv_delivery ALPHA = IN }|.
    DATA(lv_ext) = |{ lv_delivery ALPHA = OUT }|.
    " OData key keeps the padding (as in Postman), spaces URL-encoded
    DATA(lv_key) = replace( val = lv_ext sub = ` ` with = `%20` occ = 0 ).
    lv_ext = condense( lv_ext ).

    SELECT SINGLE FROM I_DeliveryDocument
      FIELDS OverallGoodsMovementStatus
      WHERE DeliveryDocument = @lv_delivery
      INTO @DATA(lv_gi_status).
    IF sy-subrc <> 0.
      rs_result-message = |Delivery { lv_ext } not found or already deleted.|.
      RETURN.
    ENDIF.

    SELECT DISTINCT ReferenceSDDocument
      FROM I_DeliveryDocumentItem
      WHERE DeliveryDocument            = @lv_delivery
        AND ReferenceSDDocumentCategory = 'C'
      INTO TABLE @lt_orders.

    DATA(lv_error) = check_cancel_requested( lt_orders ).
    IF lv_error IS NOT INITIAL.
      rs_result-message = |Delivery { lv_ext } not cancelled: { lv_error }|.
      RETURN.
    ENDIF.

    " An active invoice must be cancelled first
    SELECT SINGLE FROM I_BillingDocumentItem AS item
      INNER JOIN I_BillingDocument AS head
        ON head~BillingDocument = item~BillingDocument
      FIELDS head~BillingDocument
      WHERE item~ReferenceSDDocument        = @lv_delivery
        AND head~SDDocumentCategory         = 'M'
        AND head~BillingDocumentIsCancelled = ''
      INTO @DATA(lv_invoice).
    IF sy-subrc = 0.
      rs_result-message = |Delivery { lv_ext } not cancelled: invoice { lv_invoice ALPHA = OUT } is still active.|.
      RETURN.
    ENDIF.

    DATA(lv_header_path) = |{ gc_delivery_api }/A_OutbDeliveryHeader('{ lv_key }')|.

    " Step 1: reverse goods issue (B = partial, C = complete)
    IF lv_gi_status = 'B' OR lv_gi_status = 'C'.
      DATA(lv_date) = cl_abap_context_info=>get_system_date( ).
      lv_error = call_api(
        iv_method      = if_web_http_client=>post
        iv_read_path   = lv_header_path
        iv_action_path = |{ gc_delivery_api }/ReverseGoodsIssue?DeliveryDocument='{ lv_key }'| &&
                         |&ActualGoodsMovementDate=datetime'{ lv_date DATE = ISO }T00:00:00'|
        iv_with_etag   = abap_false ).
      IF lv_error IS NOT INITIAL.
        rs_result-message = |Delivery { lv_ext } not cancelled, goods issue reversal failed: { lv_error }|.
        RETURN.
      ENDIF.
    ENDIF.

    " Step 2: delete the delivery
    lv_error = call_api( iv_method      = if_web_http_client=>delete
                         iv_read_path   = lv_header_path
                         iv_action_path = lv_header_path ).
    IF lv_error IS NOT INITIAL.
      rs_result-message = |Delivery { lv_ext } could not be deleted: { lv_error }|.
      RETURN.
    ENDIF.

    rs_result = VALUE #( success = abap_true
                         message = |Delivery { lv_ext } cancelled successfully.| ).
  ENDMETHOD.


  METHOD short_close_sales_order.
    " [FIX 3] COMMIT ENTITIES below: allowed in the bgPF uncontrolled operation and in the
    " console, NOT inside a RAP handler/saver -> only call this class from those places.
    DATA(lv_order) = iv_sales_order.
    lv_order = |{ lv_order ALPHA = IN }|.
    DATA(lv_ext) = condense( |{ lv_order ALPHA = OUT }| ).

    SELECT FROM I_SalesOrderItem
      FIELDS SalesOrder, SalesOrderItem, SalesDocumentRjcnReason
      WHERE SalesOrder = @lv_order
      INTO TABLE @DATA(lt_items).
    IF sy-subrc <> 0.
      rs_result-message = |Sales order { lv_ext } not found or has no items.|.
      RETURN.
    ENDIF.

    DATA(lv_error) = check_cancel_requested( VALUE #( ( lv_order ) ) ).
    IF lv_error IS NOT INITIAL.
      rs_result-message = |Sales order { lv_ext } not closed: { lv_error }|.
      RETURN.
    ENDIF.

    DELETE lt_items WHERE SalesDocumentRjcnReason IS NOT INITIAL.
    IF lt_items IS INITIAL.
      rs_result = VALUE #( success = abap_true
                           message = |Sales order { lv_ext } was already closed.| ).
      RETURN.
    ENDIF.

    " Deliveries must be cancelled first
    SELECT SINGLE FROM I_DeliveryDocumentItem
      FIELDS DeliveryDocument
      WHERE ReferenceSDDocument         = @lv_order
        AND ReferenceSDDocumentCategory = 'C'
      INTO @DATA(lv_delivery).
    IF sy-subrc = 0.
      rs_result-message = |Sales order { lv_ext } not closed: delivery { lv_delivery ALPHA = OUT } still exists.|.
      RETURN.
    ENDIF.

    MODIFY ENTITIES OF I_SalesOrderTP
      ENTITY SalesOrderItem
        UPDATE FIELDS ( SalesDocumentRjcnReason )
        WITH VALUE #( FOR ls_item IN lt_items
                      ( %key-SalesOrder         = ls_item-SalesOrder
                        %key-SalesOrderItem     = ls_item-SalesOrderItem
                        SalesDocumentRjcnReason = gc_rejection_reason ) )
      FAILED   DATA(ls_failed)
      REPORTED DATA(ls_reported).

    IF ls_failed IS NOT INITIAL.
      ROLLBACK ENTITIES.
      LOOP AT ls_reported-salesorderitem INTO DATA(ls_msg) WHERE %msg IS BOUND.
        lv_error = |{ lv_error } { ls_msg-%msg->if_message~get_text( ) }|.
      ENDLOOP.
      rs_result-message = |Sales order { lv_ext } not closed:{ lv_error }|.
      RETURN.
    ENDIF.

    COMMIT ENTITIES
      RESPONSE OF I_SalesOrderTP
      FAILED   DATA(ls_commit_failed)
      REPORTED DATA(ls_commit_reported).

    IF sy-subrc <> 0 OR ls_commit_failed IS NOT INITIAL.
      ROLLBACK ENTITIES.
      LOOP AT ls_commit_reported-salesorderitem INTO DATA(ls_commit_msg) WHERE %msg IS BOUND.
        lv_error = |{ lv_error } { ls_commit_msg-%msg->if_message~get_text( ) }|.
      ENDLOOP.
      rs_result-message = |Sales order { lv_ext } not closed, save failed:{ lv_error }|.
      RETURN.
    ENDIF.

    rs_result = VALUE #( success = abap_true
                         message = |Sales order { lv_ext } short closed successfully.| ).
  ENDMETHOD.


  METHOD check_cancel_requested.
    " [FIX 2] zshopify_order-sales_order holds the number WITHOUT leading zeros (67),
    " I_SalesOrder etc. give 0000000067 -> compare both forms.
    " A cancel exists when any row of the same Shopify ID has method CancelOrder
    " (cancelOrder switches all rows; a CancelOrder record from CPI may have no SO number).
    DATA lv_long  TYPE zshopify_order-sales_order.
    DATA lv_short TYPE zshopify_order-sales_order.

    IF it_sales_orders IS INITIAL.
      rv_error = |no related sales order found.|.
      RETURN.
    ENDIF.

    LOOP AT it_sales_orders INTO DATA(lv_order).
      lv_long  = |{ lv_order ALPHA = IN }|.
      lv_short = condense( |{ lv_order ALPHA = OUT }| ).

      SELECT SINGLE FROM zshopify_order AS c
        FIELDS c~uuid
        WHERE c~method = @gc_method_cancel
          AND c~id IN ( SELECT o~id
                          FROM zshopify_order AS o
                          WHERE o~sales_order IN ( @lv_long, @lv_short ) )
        INTO @DATA(lv_uuid).
      IF sy-subrc <> 0.
        rv_error = |no { gc_method_cancel } request in staging for sales order { lv_short }.|.
        RETURN.
      ENDIF.
    ENDLOOP.
  ENDMETHOD.


  METHOD call_api.
    TRY.
        DATA(lo_client) = cl_web_http_client_manager=>create_by_http_destination(
          cl_http_destination_provider=>create_by_comm_arrangement(
            comm_scenario = 'ZSD_REVERSAL_OUT'
            service_id    = 'ZCANCEL_SO_REST' ) ).
        lo_client->accept_cookies( abap_true ).

        " 1. Read the document: CSRF token + ETag
        DATA(lo_request) = lo_client->get_http_request( ).
        lo_request->set_uri_path( iv_read_path ).
        lo_request->set_header_field( i_name = 'Accept'       i_value = 'application/json' ).
        lo_request->set_header_field( i_name = 'x-csrf-token' i_value = 'Fetch' ).

        DATA(lo_response) = lo_client->execute( if_web_http_client=>get ).
        IF lo_response->get_status( )-code <> 200.
          rv_error = get_api_error( lo_response ).
          lo_client->close( ).
          RETURN.
        ENDIF.

        DATA(lv_token) = lo_response->get_header_field( 'x-csrf-token' ).
        DATA(lv_etag)  = lo_response->get_header_field( 'etag' ).

        " 2. Execute the action
        lo_request->set_uri_path( iv_action_path ).
        lo_request->set_header_field( i_name = 'x-csrf-token' i_value = lv_token ).
        IF iv_with_etag = abap_true.
          lo_request->set_header_field( i_name = 'If-Match' i_value = lv_etag ).
        ENDIF.

        lo_response = lo_client->execute( iv_method ).
        IF lo_response->get_status( )-code NOT BETWEEN 200 AND 299.
          rv_error = get_api_error( lo_response ).
        ENDIF.
        lo_client->close( ).

      CATCH cx_http_dest_provider_error
            cx_web_http_client_error
            cx_web_message_error INTO DATA(lx_error).
        rv_error = lx_error->get_text( ).
    ENDTRY.
  ENDMETHOD.


  METHOD get_api_error.
    DATA: BEGIN OF ls_body,
            BEGIN OF error,
              BEGIN OF message,
                value TYPE string,
              END OF message,
            END OF error,
          END OF ls_body.

    DATA(ls_status) = io_response->get_status( ).
    /ui2/cl_json=>deserialize( EXPORTING json = io_response->get_text( )
                               CHANGING  data = ls_body ).

    rv_error = COND #( WHEN ls_body-error-message-value IS NOT INITIAL
                       THEN ls_body-error-message-value
                       ELSE |HTTP { ls_status-code } { ls_status-reason }| ).
  ENDMETHOD.

ENDCLASS.

