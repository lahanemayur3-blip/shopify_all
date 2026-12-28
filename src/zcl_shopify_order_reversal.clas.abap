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
"   [FIX 4] (24.12) cancel_one_invoice cancels with EML on I_BillingDocumentTP, action
"           CreateCancellationDocument, instead of API_BILLING_DOCUMENT_SRV (no communication
"           user / SAP_COM_0120 needed; the user running the job needs billing authorization).
"           Instance action: the invoice is the key; parameter D_BillgDocCrteCanclnDocP has
"           only BillingDocumentDate (= today) and ReversalReason (gc_reversal_reason).
"   [FIX 5] (24.12) get_api_error also reads innererror/errordetails (the real SAP reason),
"           detail messages first, without repeating the main text.
"   [FIX 6] (24.12) on failure the failing step's message comes FIRST, so it survives the
"           255 characters of so_message (earlier "ok" steps follow).
"   [FIX 7] (24.12) after ReverseGoodsIssue the delete waits until the delivery shows goods
"           movement status A (not yet issued): up to gc_gi_wait_tries x 2 seconds.
"   [FIX 8] (24.12) the job runs as the user who sent the cancel (e.g. the API/CPI user).
"           Without billing / delivery authorization, CDS access control HID the invoice, so
"           the invoice step was skipped and SAP refused the goods issue reversal. Now:
"           - all reads of SAP's billing / delivery / sales order views: WITH PRIVILEGED ACCESS
"           - invoice cancel: MODIFY ENTITIES ... PRIVILEGED (I_BillingDocumentTP says
"             "with privileged mode")
"           - item rejection: MODIFY ENTITIES ... PRIVILEGED on I_SalesOrderTP  [CHECK]
"           check_cancel_requested stays the gate before every change (privileged steps skip
"           the user's own authorization). Failure messages start with [user].
"   [FIX 5] (24.12) %cid added to the action call (dump BEHAVIOR_CONTRACT_VIOLATION, MISSING_CID).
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
    " [FIX 4] reversal reason for the invoice cancellation. Empty until FI / SD gives a code.
    CONSTANTS gc_reversal_reason TYPE stgrd VALUE ''.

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
      gc_delivery_api     TYPE string VALUE '/sap/opu/odata/sap/API_OUTBOUND_DELIVERY_SRV;v=2',
      gc_gi_wait_tries    TYPE i VALUE 5.          " [FIX 7] x 2 seconds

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
      FROM I_BillingDocumentItem WITH PRIVILEGED ACCESS AS item          " [FIX 8]
      INNER JOIN I_BillingDocument WITH PRIVILEGED ACCESS AS head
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
      IF ls_one-success = abap_false.
        " [FIX 6] failing step first
        INSERT ls_one-message INTO lt_messages INDEX 1.
        " Stop: deliveries cannot be removed while an invoice is active
        rs_result = VALUE #( success = abap_false
                             message = |[{ cl_abap_context_info=>get_user_technical_name( ) }] | &&
                                       concat_lines_of( table = lt_messages sep = ` ` ) ).   " [FIX 8]
        RETURN.
      ENDIF.
      APPEND ls_one-message TO lt_messages.
    ENDLOOP.

    " Next step: deliveries (which then short closes the sales order)
    DATA(ls_next) = cancel_delivery( iv_sales_order ).
    " [FIX 6] a failure of the next step goes first
    IF ls_next-success = abap_true.
      APPEND ls_next-message TO lt_messages.
    ELSE.
      INSERT ls_next-message INTO lt_messages INDEX 1.
    ENDIF.

    rs_result = VALUE #( success = ls_next-success
                         message = concat_lines_of( table = lt_messages sep = ` ` ) ).
    " [FIX 8] who ran the job, in front so it survives the 255 characters
    IF rs_result-success = abap_false.
      rs_result-message = |[{ cl_abap_context_info=>get_user_technical_name( ) }] { rs_result-message }|.
    ENDIF.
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
      WITH PRIVILEGED ACCESS              " [FIX 8]
      WHERE ReferenceSDDocument         = @lv_order
        AND ReferenceSDDocumentCategory = 'C'
      INTO TABLE @lt_deliveries.

    IF lt_deliveries IS INITIAL.
      APPEND |Sales order { lv_ext }: no delivery to cancel.| TO lt_messages.
    ENDIF.

    LOOP AT lt_deliveries INTO DATA(lv_delivery).
      DATA(ls_one) = cancel_one_delivery( lv_delivery ).
      IF ls_one-success = abap_false.
        " [FIX 6] failing step first
        INSERT ls_one-message INTO lt_messages INDEX 1.
        " Stop: the sales order cannot be closed while a delivery exists
        rs_result = VALUE #( success = abap_false
                             message = concat_lines_of( table = lt_messages sep = ` ` ) ).
        RETURN.
      ENDIF.
      APPEND ls_one-message TO lt_messages.
    ENDLOOP.

    " Next step: short close the sales order
    DATA(ls_next) = short_close_sales_order( iv_sales_order ).
    " [FIX 6] a failure of the next step goes first
    IF ls_next-success = abap_true.
      APPEND ls_next-message TO lt_messages.
    ELSE.
      INSERT ls_next-message INTO lt_messages INDEX 1.
    ENDIF.

    rs_result = VALUE #( success = ls_next-success
                         message = concat_lines_of( table = lt_messages sep = ` ` ) ).
  ENDMETHOD.


  METHOD cancel_one_invoice.
    DATA lt_orders TYPE ty_sales_orders.

    DATA(lv_invoice) = iv_billing_document.
    lv_invoice = |{ lv_invoice ALPHA = IN }|.
    DATA(lv_ext) = condense( |{ lv_invoice ALPHA = OUT }| ).

    SELECT SINGLE FROM I_BillingDocument
      WITH PRIVILEGED ACCESS              " [FIX 8]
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
      WITH PRIVILEGED ACCESS              " [FIX 8]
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

    " [FIX 4] Cancel with EML (runs in the bgPF job -> COMMIT ENTITIES allowed here)
    lv_error = ``.

    " ---- Action call ------------------------------------------------------------------------
    " Instance action on the invoice; cancellation date = today, reason = gc_reversal_reason
    MODIFY ENTITIES OF i_billingdocumenttp PRIVILEGED        " [FIX 8]
      ENTITY BillingDocument
        EXECUTE CreateCancellationDocument
        FROM VALUE #( ( %cid                 = 'CANCEL_INVOICE'   " [FIX 5] mandatory: action creates a new document
                        %key-BillingDocument = lv_invoice
                        %param = VALUE #( BillingDocumentDate = cl_abap_context_info=>get_system_date( )
                                          ReversalReason      = gc_reversal_reason ) ) )
      FAILED   DATA(ls_failed)
      REPORTED DATA(ls_reported).

    LOOP AT ls_reported-billingdocument INTO DATA(ls_rep) WHERE %msg IS BOUND.
      lv_error = |{ lv_error } { ls_rep-%msg->if_message~get_text( ) }|.
    ENDLOOP.
    IF ls_failed IS NOT INITIAL.
      ROLLBACK ENTITIES.
      rs_result-message = |Invoice { lv_ext } not cancelled:{ COND string( WHEN lv_error IS INITIAL THEN ` action failed` ELSE lv_error ) }|.
      RETURN.
    ENDIF.

    " ---- Save -------------------------------------------------------------------------------
    COMMIT ENTITIES
      RESPONSE OF i_billingdocumenttp
      FAILED   DATA(ls_commit_failed)
      REPORTED DATA(ls_commit_reported).
    DATA(lv_commit_rc) = sy-subrc.
    LOOP AT ls_commit_reported-billingdocument INTO DATA(ls_crep) WHERE %msg IS BOUND.
      lv_error = |{ lv_error } { ls_crep-%msg->if_message~get_text( ) }|.
    ENDLOOP.
    IF lv_commit_rc <> 0 OR ls_commit_failed IS NOT INITIAL.
      ROLLBACK ENTITIES.
      rs_result-message = |Invoice { lv_ext } not cancelled, save failed:{ COND string( WHEN lv_error IS INITIAL THEN ` no message from SAP` ELSE lv_error ) }|.
      RETURN.
    ENDIF.

    " Do not rely on the action result alone
    SELECT SINGLE FROM I_BillingDocument
      WITH PRIVILEGED ACCESS              " [FIX 8]
      FIELDS BillingDocumentIsCancelled
      WHERE BillingDocument = @lv_invoice
      INTO @DATA(lv_cancelled).

    IF lv_cancelled = abap_true.
      rs_result = VALUE #( success = abap_true
                           message = |Invoice { lv_ext } cancelled successfully.| ).
    ELSE.
      rs_result-message = |Cancellation of invoice { lv_ext } was saved but is not confirmed. Check the invoice.{ lv_error }|.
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
      WITH PRIVILEGED ACCESS              " [FIX 8]
      FIELDS OverallGoodsMovementStatus
      WHERE DeliveryDocument = @lv_delivery
      INTO @DATA(lv_gi_status).
    IF sy-subrc <> 0.
      rs_result-message = |Delivery { lv_ext } not found or already deleted.|.
      RETURN.
    ENDIF.

    SELECT DISTINCT ReferenceSDDocument
      FROM I_DeliveryDocumentItem
      WITH PRIVILEGED ACCESS              " [FIX 8]
      WHERE DeliveryDocument            = @lv_delivery
        AND ReferenceSDDocumentCategory = 'C'
      INTO TABLE @lt_orders.

    DATA(lv_error) = check_cancel_requested( lt_orders ).
    IF lv_error IS NOT INITIAL.
      rs_result-message = |Delivery { lv_ext } not cancelled: { lv_error }|.
      RETURN.
    ENDIF.

    " An active invoice must be cancelled first
    SELECT SINGLE FROM I_BillingDocumentItem WITH PRIVILEGED ACCESS AS item          " [FIX 8]
      INNER JOIN I_BillingDocument WITH PRIVILEGED ACCESS AS head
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

      " [FIX 7] Wait until the reversal is visible (status A = not yet issued) before deleting
      DATA(lv_try) = 0.
      DO.
        SELECT SINGLE FROM I_DeliveryDocument
          WITH PRIVILEGED ACCESS              " [FIX 8]
          FIELDS OverallGoodsMovementStatus
          WHERE DeliveryDocument = @lv_delivery
          INTO @lv_gi_status.
        IF lv_gi_status = 'A' OR lv_gi_status IS INITIAL.
          EXIT.
        ENDIF.
        lv_try = lv_try + 1.
        IF lv_try > gc_gi_wait_tries.
          rs_result-message = |Delivery { lv_ext } not deleted: goods issue reversal sent, but the delivery still shows goods movement status { lv_gi_status } after { gc_gi_wait_tries * 2 } s. Run the cancel again.|.
          RETURN.
        ENDIF.
        WAIT UP TO 2 SECONDS.
      ENDDO.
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
      WITH PRIVILEGED ACCESS              " [FIX 8]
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
      WITH PRIVILEGED ACCESS              " [FIX 8]
      FIELDS DeliveryDocument
      WHERE ReferenceSDDocument         = @lv_order
        AND ReferenceSDDocumentCategory = 'C'
      INTO @DATA(lv_delivery).
    IF sy-subrc = 0.
      rs_result-message = |Sales order { lv_ext } not closed: delivery { lv_delivery ALPHA = OUT } still exists.|.
      RETURN.
    ENDIF.

    " [FIX 8][CHECK] PRIVILEGED needs "with privileged mode" in the I_SalesOrderTP interface BDEF.
    " If activation says it is not allowed, delete the word PRIVILEGED (the job user then
    " needs sales order change authorization).
    MODIFY ENTITIES OF I_SalesOrderTP PRIVILEGED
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
            service_id    = 'ZSD_REVERSAL_REST' ) ).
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
    " [FIX 5] OData V2 error body:
    "   { "error": { "code": "...", "message": { "lang": "en", "value": "<main text>" },
    "               "innererror": { ..., "errordetails": [ { "code": "VL/123",
    "                                                        "message": "<detail>",
    "                                                        "severity": "error" }, ... ] } } }
    " Result: detail messages first (the real reason), then the main text if it is different.
    TYPES: BEGIN OF ty_detail,
             code     TYPE string,
             message  TYPE string,
             severity TYPE string,
           END OF ty_detail.
    DATA: BEGIN OF ls_body,
            BEGIN OF error,
              code TYPE string,
              BEGIN OF message,
                value TYPE string,
              END OF message,
              BEGIN OF innererror,
                errordetails TYPE STANDARD TABLE OF ty_detail WITH EMPTY KEY,
              END OF innererror,
            END OF error,
          END OF ls_body.
    DATA lt_texts TYPE string_table.

    DATA(ls_status) = io_response->get_status( ).
    /ui2/cl_json=>deserialize( EXPORTING json = io_response->get_text( )
                               CHANGING  data = ls_body ).

    " Details: errors first, then the rest; no duplicates, not the main text again
    LOOP AT ls_body-error-innererror-errordetails INTO DATA(ls_det)
         WHERE severity = `error` OR severity = `abort`.
      IF ls_det-message IS NOT INITIAL AND ls_det-message <> ls_body-error-message-value
         AND NOT line_exists( lt_texts[ table_line = ls_det-message ] ).
        APPEND ls_det-message TO lt_texts.
      ENDIF.
    ENDLOOP.
    LOOP AT ls_body-error-innererror-errordetails INTO ls_det
         WHERE severity <> `error` AND severity <> `abort`.
      IF ls_det-message IS NOT INITIAL AND ls_det-message <> ls_body-error-message-value
         AND NOT line_exists( lt_texts[ table_line = ls_det-message ] ).
        APPEND ls_det-message TO lt_texts.
      ENDIF.
    ENDLOOP.
    IF ls_body-error-message-value IS NOT INITIAL.
      APPEND ls_body-error-message-value TO lt_texts.
    ENDIF.

    rv_error = COND #( WHEN lt_texts IS NOT INITIAL
                       THEN concat_lines_of( table = lt_texts sep = ` / ` )
                       ELSE |HTTP { ls_status-code } { ls_status-reason }| ).
  ENDMETHOD.

ENDCLASS.

