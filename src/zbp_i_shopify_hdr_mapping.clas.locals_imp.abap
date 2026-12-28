" =====================================================================================
" ZBP_I_SHOPIFY_HDR_MAPPING  -  Local Types (complete). Replace the whole tab with this.
" Changes vs. your 19.12 backup:
"   1. get_instance_features : button also disabled when a CreateOrder already has an SO
"   2. process_create        : duplicate guard at the top (buffer + DB check)
"   3. lsc_zi_shopify_hdr_mapping (NEW, at the end): saver that writes every changed header
"      field (PATCH from outside + SO / status / message from processOrder) to zshopify_order
"   4. (21.12) update enabled: global auth allows %update, feature control disables update
"      once a sales order exists
"   5. (21.12) item editing: header feature control for create-by-association (%assoc-_Item),
"      NEW handler lhc_shopifyorderitem (item feature control + checkLine validation),
"      saver inserts / updates / deletes zshopify_order lines
"   6. (21.12) method drives the SO: CreateOrder = create, EditOrder = items (process_change),
"      UpdateOrder = partner name/address/phone (process_update)
"   7. (22.12) DeleteOrder = staging only: static action deleteOrder( ShopifyOrderId ) sets
"      method = 'DeleteOrder', so_status = 'X' on all rows of that ID; no SAP change.
"      A DeleteOrder record in processOrder also only gets status X.
"   8. (23.12) static action editOrder( ShopifyOrderId, _Items[ Sku, Quantity ] ) edits the SAME
"      order: rows of the existing CreateOrder message are changed in place (quantity = new total,
"      0 = remove, new SKU = new line, METHOD stays CreateOrder) and, if that message already has
"      a sales order, the SO is changed in the same call (change_so_items). If the SO change
"      fails nothing is saved and the caller gets the SAP message. c_edit_changes_so = abap_false
"      -> staging table only. process_change is split: SO part moved to change_so_items.
"   9. (23.12) static action cancelOrder( ShopifyOrderId ): no status checks. If the order has a
"      sales order (any row of the ID), all its open items are rejected (c_reject_reason); the SO
"      is never deleted. Rows are updated in place: method = 'CancelOrder', status/message set,
"      sales order number kept. If SAP refuses the rejection the cancel is still saved, with
"      status E + SAP's reason, and the caller gets a warning. A CancelOrder record in
"      processOrder does the same (cancel_so); process_delete (deleted the SO) is removed.
"  10. (23.12) cancel_so rejects the items through ZCL_SHOPIFY_SO_API=>reject_sales_order_items
"      (API_SALES_ORDER_SRV, PATCH A_SalesOrderItem) instead of I_SalesOrderTP. That call is
"      separate from our save, so a refusal by SAP can no longer roll back the cancel: the rows
"      are always saved, with status E and SAP's real message when items were not rejected.
"      Rejection reason: only in c_reject_reason (used by cancel and by edit quantity 0).
"  11. (23.12) [CANCEL-BG] cancel runs the full reversal of ZCL_SHOPIFY_ORDER_REVERSAL
"      (cancel invoice -> reverse GI + delete delivery -> reject items) in the BACKGROUND
"      (bgPF, ZCL_SHOPIFY_CANCEL_BGOP), started by the saver after our save is committed.
"      The row first gets status W "cancel running"; the background job sets S or E with
"      the reversal's message. Rejection reason now comes from
"      zcl_shopify_order_reversal=>gc_rejection_reason (one place for both classes).
"      All changes for this point are marked [CANCEL-BG].
" Everything else is your code unchanged.
" =====================================================================================
CLASS lcl_delete_buffer DEFINITION FINAL.
  PUBLIC SECTION.
    " Shopify IDs flagged by deleteOrder; written by the saver (no DB writes allowed in the action)
    CLASS-DATA gt_ids TYPE STANDARD TABLE OF zshopify_order-id WITH EMPTY KEY.
ENDCLASS.

CLASS lcl_cancel_buffer DEFINITION FINAL.
  PUBLIC SECTION.
    " Shopify IDs cancelled by cancelOrder; the saver switches their method to 'CancelOrder'
    CLASS-DATA gt_ids TYPE STANDARD TABLE OF zshopify_order-id WITH EMPTY KEY.
    " [CANCEL-BG] reversal jobs the saver hands to the background (bgPF)
    TYPES: BEGIN OF ty_job,
             id          TYPE zshopify_order-id,
             sales_order TYPE zshopify_order-sales_order,
           END OF ty_job.
    CLASS-DATA gt_jobs TYPE STANDARD TABLE OF ty_job WITH EMPTY KEY.
ENDCLASS.

CLASS lcl_edit_buffer DEFINITION FINAL.
  PUBLIC SECTION.
    " Changed + new rows of a CreateOrder message prepared by editOrder; written by the saver
    CLASS-DATA gt_rows TYPE STANDARD TABLE OF zshopify_order WITH EMPTY KEY.
ENDCLASS.

CLASS lcl_return_buffer DEFINITION FINAL.
  PUBLIC SECTION.
    " [RETURN] customer returns the saver hands to the background (bgPF, ZCL_SHOPIFY_RETURN_BGOP)
    CLASS-DATA gt_jobs TYPE STANDARD TABLE OF zcl_shopify_return_bgop=>ty_job WITH EMPTY KEY.
ENDCLASS.
CLASS lhc_shopifyorder DEFINITION INHERITING FROM cl_abap_behavior_handler.
  PRIVATE SECTION.
    CONSTANTS:
      BEGIN OF c_method,
        create TYPE c LENGTH 15 VALUE 'CreateOrder',
        update TYPE c LENGTH 15 VALUE 'UpdateOrder',
        edit   TYPE c LENGTH 15 VALUE 'EditOrder',
        cancel TYPE c LENGTH 15 VALUE 'CancelOrder',   " rejects the SO items (cancel_so)
        delete TYPE c LENGTH 15 VALUE 'DeleteOrder',
        return TYPE c LENGTH 15 VALUE 'ReturnOrder',   " [RETURN] refund -> customer return
      END OF c_method,
      BEGIN OF c_status,
        success TYPE c LENGTH 1 VALUE 'S',
        error   TYPE c LENGTH 1 VALUE 'E',
        waiting TYPE c LENGTH 1 VALUE 'W',
        skipped TYPE c LENGTH 1 VALUE 'X',
      END OF c_status,
      " >>> Rejection reason for cancel (and edit quantity 0). Change it ONLY here. <<<
      " [CANCEL-BG] one place for the rejection reason: ZCL_SHOPIFY_ORDER_REVERSAL
      c_reject_reason TYPE c LENGTH 2 VALUE zcl_shopify_order_reversal=>gc_rejection_reason,
      c_edit_changes_so TYPE abap_bool VALUE abap_true.   " editOrder also changes the sales order
    TYPES:
      ty_order TYPE STRUCTURE FOR READ RESULT zi_shopify_hdr_mapping\\ShopifyOrder,
      tt_items TYPE TABLE FOR READ RESULT zi_shopify_hdr_mapping\\ShopifyOrder\_Item,
      BEGIN OF ty_outcome,
        sales_order TYPE c LENGTH 10,
        status      TYPE c LENGTH 1,
        message     TYPE string,
      END OF ty_outcome,
      BEGIN OF ty_qty,
        product TYPE c LENGTH 40,
        plant   TYPE c LENGTH 4,
        qty     TYPE decfloat34,
      END OF ty_qty.
    METHODS get_global_authorizations FOR GLOBAL AUTHORIZATION
      IMPORTING REQUEST requested_authorizations FOR ShopifyOrder RESULT result.
    METHODS lock FOR LOCK
      IMPORTING keys FOR LOCK ShopifyOrder.
    METHODS get_instance_features FOR INSTANCE FEATURES
      IMPORTING keys REQUEST requested_features FOR ShopifyOrder RESULT result.
    METHODS processOrder FOR MODIFY
      IMPORTING keys FOR ACTION ShopifyOrder~processOrder RESULT result.
    METHODS process_create IMPORTING order TYPE ty_order items TYPE tt_items
                           RETURNING VALUE(r) TYPE ty_outcome.
    METHODS deleteOrder FOR MODIFY
      IMPORTING keys FOR ACTION ShopifyOrder~deleteOrder.
    METHODS editOrder FOR MODIFY
      IMPORTING keys FOR ACTION ShopifyOrder~editOrder.
    METHODS cancelOrder FOR MODIFY
      IMPORTING keys FOR ACTION ShopifyOrder~cancelOrder.
    METHODS cancel_so IMPORTING id       TYPE zshopify_order-id
                                reason   TYPE clike OPTIONAL
                      RETURNING VALUE(r) TYPE ty_outcome.
    METHODS process_change IMPORTING order TYPE ty_order items TYPE tt_items
                           RETURNING VALUE(r) TYPE ty_outcome.
    METHODS change_so_items IMPORTING sales_order TYPE clike
                                      items       TYPE tt_items
                            RETURNING VALUE(r)    TYPE ty_outcome.
    METHODS process_update IMPORTING order    TYPE ty_order
                           RETURNING VALUE(r) TYPE ty_outcome.
    METHODS process_cancel IMPORTING order    TYPE ty_order
                           RETURNING VALUE(r) TYPE ty_outcome.
    METHODS process_return IMPORTING order TYPE ty_order items TYPE tt_items
                           RETURNING VALUE(r) TYPE ty_outcome.
    METHODS newer_change_exists IMPORTING order    TYPE ty_order
                                RETURNING VALUE(r) TYPE abap_bool.
    METHODS so_error_text IMPORTING reported TYPE data
                                    fallback TYPE string
                          RETURNING VALUE(r) TYPE string.
ENDCLASS.
CLASS lhc_shopifyorder IMPLEMENTATION.
  METHOD get_global_authorizations.
    " TODO: replace with AUTHORITY-CHECK on your own IAM authorization object
    IF requested_authorizations-%update = if_abap_behv=>mk-on.
      result-%update = if_abap_behv=>auth-allowed.
    ENDIF.
    IF requested_authorizations-%action-processOrder = if_abap_behv=>mk-on.
      result-%action-processOrder = if_abap_behv=>auth-allowed.
    ENDIF.

    IF requested_authorizations-%action-deleteOrder = if_abap_behv=>mk-on.
      result-%action-deleteOrder = if_abap_behv=>auth-allowed.
    ENDIF.
    IF requested_authorizations-%action-cancelOrder = if_abap_behv=>mk-on.
      result-%action-cancelOrder = if_abap_behv=>auth-allowed.
    ENDIF.
    IF requested_authorizations-%action-editOrder = if_abap_behv=>mk-on.
      result-%action-editOrder = if_abap_behv=>auth-allowed.
    ENDIF.
  ENDMETHOD.
  METHOD lock.
  ENDMETHOD.
  METHOD get_instance_features.
    READ ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE
      ENTITY ShopifyOrder FIELDS ( Method SalesOrder SoStatus BaseSalesOrder ) WITH CORRESPONDING #( keys )
      RESULT DATA(orders).

    result = VALUE #( FOR o IN orders
      ( %tky                 = o-%tky
        " Button: off when done/skipped, or when a CreateOrder already has a sales order
        %action-processOrder = COND #( WHEN o-SoStatus = c_status-success
                                         OR o-SoStatus = c_status-skipped
                                         OR ( o-Method = c_method-create AND o-SalesOrder IS NOT INITIAL )
                                       THEN if_abap_behv=>fc-o-disabled
                                       ELSE if_abap_behv=>fc-o-enabled )
        " Edit (PATCH): off once a sales order exists for this order message
        %update              = COND #( WHEN o-SalesOrder IS NOT INITIAL
                                       THEN if_abap_behv=>fc-o-disabled
                                       ELSE if_abap_behv=>fc-o-enabled )
        " Add line (POST .../_Item): same rule
        %assoc-_Item         = COND #( WHEN o-SalesOrder IS NOT INITIAL
                                       THEN if_abap_behv=>fc-o-disabled
                                       ELSE if_abap_behv=>fc-o-enabled ) ) ).
  ENDMETHOD.
  METHOD processOrder.
    READ ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE
      ENTITY ShopifyOrder ALL FIELDS WITH CORRESPONDING #( keys )
        RESULT DATA(orders)
      ENTITY ShopifyOrder BY \_Item ALL FIELDS WITH CORRESPONDING #( keys )
        RESULT DATA(items).
    DATA order_items TYPE tt_items.
    DATA outcome     TYPE ty_outcome.
    LOOP AT orders INTO DATA(order).
      order_items = VALUE #( FOR i IN items
                             WHERE ( ShopifyOrderId = order-ShopifyOrderId AND Method      = order-Method
                                 AND UpdatedDate    = order-UpdatedDate    AND UpdatedTime = order-UpdatedTime )
                             ( i ) ).
      outcome = SWITCH #( order-Method
        WHEN c_method-create THEN process_create( order = order items = order_items )
        WHEN c_method-edit   THEN process_change( order = order items = order_items )   " items
        WHEN c_method-update THEN process_update( order )                               " name/address/phone
        WHEN c_method-delete THEN VALUE #( status  = c_status-skipped                   " staging only
                                           message = `Deleted in Shopify - no SAP action` )
        WHEN c_method-cancel THEN cancel_so( id = order-ShopifyOrderId reason = order-CancelReason )
        WHEN c_method-return THEN process_return( order = order items = order_items )   " [RETURN]
        ELSE VALUE #( status = c_status-error message = |Unknown method { order-Method }| ) ).
      MODIFY ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE
        ENTITY ShopifyOrder
          UPDATE FIELDS ( SalesOrder SoStatus SoMessage )
          WITH VALUE #( ( %tky       = order-%tky
                          SalesOrder = outcome-sales_order
                          SoStatus   = outcome-status
                          SoMessage  = outcome-message ) ).
      APPEND VALUE #( %tky = order-%tky
                      %msg = new_message_with_text(
                               severity = SWITCH #( outcome-status
                                            WHEN c_status-success THEN if_abap_behv_message=>severity-success
                                            WHEN c_status-error   THEN if_abap_behv_message=>severity-error
                                            WHEN c_status-waiting THEN if_abap_behv_message=>severity-warning
                                            ELSE if_abap_behv_message=>severity-information )
                               text     = outcome-message ) )
        TO reported-shopifyorder.
    ENDLOOP.
    READ ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE
      ENTITY ShopifyOrder ALL FIELDS WITH CORRESPONDING #( keys )
      RESULT DATA(updated).
    result = VALUE #( FOR u IN updated ( %tky = u-%tky %param = u ) ).
  ENDMETHOD.
  METHOD process_create.
    DATA lv_so    TYPE string.
    DATA lv_error TYPE string.
    " ---- Duplicate guard: never create a second sales order for the same Shopify order ----
    IF order-SalesOrder IS NOT INITIAL.
      r = VALUE #( sales_order = order-SalesOrder status = c_status-skipped
                   message = |Sales order { order-SalesOrder } already exists for this order| ).
      RETURN.
    ENDIF.
    SELECT SINGLE sales_order FROM zshopify_order
      WHERE id          =  @order-ShopifyOrderId
        AND method      =  @c_method-create
        AND sales_order <> @space
      INTO @DATA(lv_existing_so).
    IF sy-subrc = 0.
      r = VALUE #( sales_order = lv_existing_so status = c_status-skipped
                   message = |Sales order { lv_existing_so } already exists for this order| ).
      RETURN.
    ENDIF.
    IF order-BaseSalesOrder IS NOT INITIAL.
      r = VALUE #( sales_order = order-BaseSalesOrder status = c_status-skipped
                   message = |Sales order { order-BaseSalesOrder } already created for this order| ).
      RETURN.
    ENDIF.
    SELECT SINGLE @abap_true FROM zshopify_order
      WHERE id = @order-ShopifyOrderId AND method IN ( @c_method-cancel, @c_method-delete )
      INTO @DATA(lv_cancelled).
    IF lv_cancelled = abap_true.
      r = VALUE #( status = c_status-skipped message = `Cancelled in Shopify before SO creation` ).
      RETURN.
    ENDIF.
    IF order-SalesOrderType IS INITIAL OR order-SalesOrganization IS INITIAL
       OR order-DistributionChannel IS INITIAL OR order-Division IS INITIAL.
      lv_error = `Order type / sales area mapping missing for channel SHOPIFY`.
    ELSEIF order-SoldToParty IS INITIAL.
      lv_error = |No SAP customer mapped for { order-FinalStatus }|.
    ELSEIF items IS INITIAL.
      lv_error = `Order has no line items`.
    ELSE.
      LOOP AT items INTO DATA(chk) WHERE Product IS INITIAL OR Plant IS INITIAL.
        lv_error = |Material or plant mapping missing for SKU { chk-Sku } / location { chk-LocationId }|.
        EXIT.
      ENDLOOP.
    ENDIF.
    IF lv_error IS INITIAL.
      NEW zcl_shopify_so_api( )->create_sales_order(
        EXPORTING is_order       = CORRESPONDING #( order )
                  it_items       = CORRESPONDING #( items )
        IMPORTING ev_sales_order = lv_so
                  ev_error       = lv_error ).
    ENDIF.
    r = COND #( WHEN lv_error IS INITIAL
                THEN VALUE #( sales_order = lv_so status = c_status-success
                              message = |Sales order { lv_so } created| )
                ELSE VALUE #( status = c_status-error message = lv_error ) ).
  ENDMETHOD.
  METHOD process_change.
    " An update that carries cancelled_at is a cancellation
    IF order-CancelledAt IS NOT INITIAL.
      r = process_cancel( order ).
      RETURN.
    ENDIF.
    " Only the latest snapshot counts
    IF newer_change_exists( order ) = abap_true.
      r = VALUE #( sales_order = order-BaseSalesOrder status = c_status-skipped
                   message = `Superseded by a newer Shopify update` ).
      RETURN.
    ENDIF.
    IF order-BaseSalesOrder IS INITIAL.
      r = VALUE #( status = c_status-waiting
                   message = `Waiting: the CreateOrder message has no sales order yet` ).
      RETURN.
    ENDIF.
    r = change_so_items( sales_order = order-BaseSalesOrder items = items ).
  ENDMETHOD.

  METHOD change_so_items.
    " items = the COMPLETE target state of the order (all lines). SKU on several lines -> summed.
    LOOP AT items INTO DATA(chk) WHERE Product IS INITIAL OR Plant IS INITIAL.
      r = VALUE #( sales_order = sales_order status = c_status-error
                   message = |Material or plant mapping missing for SKU { chk-Sku }| ).
      RETURN.
    ENDLOOP.
    " Target state: total current quantity per SAP product
    DATA target TYPE SORTED TABLE OF ty_qty WITH UNIQUE KEY product.
    LOOP AT items INTO DATA(it).
      ASSIGN target[ product = it-Product ] TO FIELD-SYMBOL(<t>).
      IF sy-subrc = 0.
        <t>-qty = <t>-qty + it-LineItemQuantity.
      ELSE.
        INSERT VALUE #( product = it-Product plant = it-Plant qty = it-LineItemQuantity ) INTO TABLE target.
      ENDIF.
    ENDLOOP.
    " I_SalesOrderTP needs the internal number with leading zeros (74 -> 0000000074)
    DATA lv_vbeln TYPE i_salesordertp-SalesOrder.
    lv_vbeln = |{ condense( CONV string( sales_order ) ) ALPHA = IN WIDTH = 10 }|.
    READ ENTITIES OF i_salesordertp
      ENTITY SalesOrder BY \_Item
        FIELDS ( Product RequestedQuantity SalesDocumentRjcnReason )
        WITH VALUE #( ( SalesOrder = lv_vbeln ) )
      RESULT DATA(so_items)
      FAILED DATA(read_failed).
    IF read_failed IS NOT INITIAL.
      r = VALUE #( sales_order = sales_order status = c_status-error
                   message = |Sales order { sales_order } could not be read| ).
      RETURN.
    ENDIF.
    DATA updates   TYPE TABLE FOR UPDATE i_salesordertp\\SalesOrderItem.
    DATA additions TYPE STANDARD TABLE OF ty_qty WITH EMPTY KEY.
    DATA first     TYPE abap_bool.
    LOOP AT target INTO DATA(t).
      first = abap_true.
      LOOP AT so_items INTO DATA(si) WHERE Product = t-product AND SalesDocumentRjcnReason IS INITIAL.
        IF first = abap_true AND t-qty > 0.
          IF si-RequestedQuantity <> t-qty.
            APPEND VALUE #( %tky = si-%tky
                            RequestedQuantity = t-qty
                            %control-RequestedQuantity = if_abap_behv=>mk-on ) TO updates.
          ENDIF.
        ELSE.
          " quantity 0 in Shopify, or a second SO item for the same product
          APPEND VALUE #( %tky = si-%tky
                          SalesDocumentRjcnReason = c_reject_reason
                          %control-SalesDocumentRjcnReason = if_abap_behv=>mk-on ) TO updates.
        ENDIF.
        first = abap_false.
      ENDLOOP.
      IF first = abap_true AND t-qty > 0.     " product not on the SO yet
        APPEND t TO additions.
      ENDIF.
    ENDLOOP.
    IF updates IS INITIAL AND additions IS INITIAL.
      r = VALUE #( sales_order = sales_order status = c_status-skipped
                   message = |No item change against sales order { sales_order }| ).
      RETURN.
    ENDIF.
    DATA new_items TYPE TABLE FOR CREATE i_salesordertp\\SalesOrder\_Item.
    IF additions IS NOT INITIAL.
      new_items = VALUE #( ( SalesOrder = lv_vbeln
                             %target    = VALUE #( FOR a IN additions INDEX INTO idx
                                                   ( %cid              = |ADD_{ idx }|
                                                     Product           = a-product
                                                     RequestedQuantity = a-qty
                                                     Plant             = a-plant ) ) ) ).
    ENDIF.
    MODIFY ENTITIES OF i_salesordertp
      ENTITY SalesOrderItem
        UPDATE FROM updates
      ENTITY SalesOrder
        CREATE BY \_Item FIELDS ( Product RequestedQuantity Plant ) WITH new_items
      FAILED DATA(failed_so)
      REPORTED DATA(reported_so).
    IF failed_so IS NOT INITIAL.
      r = VALUE #( sales_order = sales_order status = c_status-error
                   message = so_error_text( reported = reported_so
                                            fallback = |Change of sales order { sales_order } failed| ) ).
    ELSE.
      r = VALUE #( sales_order = sales_order status = c_status-success
                   message = |SO { sales_order } changed: { lines( updates ) } item(s) updated/rejected, { lines( additions ) } added| ).
    ENDIF.
  ENDMETHOD.
  METHOD process_update.
    " UpdateOrder: push the new name / address / phone of this message to the SO partners
    IF order-BaseSalesOrder IS INITIAL.
      r = VALUE #( status = c_status-waiting
                   message = `Waiting: the CreateOrder message has no sales order yet` ).
      RETURN.
    ENDIF.

    " Only the latest UpdateOrder counts
    SELECT SINGLE @abap_true FROM zshopify_order
      WHERE id     = @order-ShopifyOrderId
        AND method = @c_method-update
        AND (    updated_date > @order-UpdatedDate
              OR ( updated_date = @order-UpdatedDate AND updated_time > @order-UpdatedTime ) )
      INTO @DATA(lv_newer).
    IF lv_newer = abap_true.
      r = VALUE #( sales_order = order-BaseSalesOrder status = c_status-skipped
                   message = `Superseded by a newer Shopify update` ).
      RETURN.
    ENDIF.

    DATA lv_error TYPE string.
    NEW zcl_shopify_so_api( )->update_partner_addresses(
      EXPORTING iv_sales_order = order-BaseSalesOrder
                is_order       = CORRESPONDING #( order )
      IMPORTING ev_error       = lv_error ).

    r = COND #( WHEN lv_error IS INITIAL
                THEN VALUE #( sales_order = order-BaseSalesOrder status = c_status-success
                              message = |SO { order-BaseSalesOrder }: sold-to / bill-to name, address and phone updated| )
                ELSE VALUE #( sales_order = order-BaseSalesOrder status = c_status-error
                              message = lv_error ) ).
  ENDMETHOD.

  METHOD process_cancel.
    " EditOrder carrying cancelled_at -> same as a cancel by ID
    r = cancel_so( id = order-ShopifyOrderId reason = order-CancelReason ).
  ENDMETHOD.

  METHOD cancel_so.
    " [CANCEL-BG] Cancel: no status checks. If the Shopify order has a sales order (any row of
    " the ID), the full reversal (invoice -> goods issue + delivery -> item rejection) is
    " queued; the saver starts it in the background AFTER our save is committed, because the
    " reversal commits on its own (COMMIT ENTITIES), which is not allowed inside this action,
    " and it needs the CancelOrder row to be visible in the database.
    DATA lv_so TYPE zshopify_order-sales_order.

    SELECT sales_order FROM zshopify_order
      WHERE id = @id AND sales_order <> @space
      INTO @lv_so UP TO 1 ROWS.
    ENDSELECT.
    IF lv_so IS INITIAL.
      r = VALUE #( status = c_status-skipped
                   message = `Cancelled in Shopify; no SAP sales order exists` ).
      RETURN.
    ENDIF.

    IF NOT line_exists( lcl_cancel_buffer=>gt_jobs[ id = id ] ).
      APPEND VALUE #( id = id sales_order = lv_so ) TO lcl_cancel_buffer=>gt_jobs.
    ENDIF.

    DATA(lv_reason) = COND string( WHEN reason IS NOT INITIAL THEN | ({ reason })| ).
    r = VALUE #( sales_order = lv_so status = c_status-waiting
                 message = |Cancel running for SO { lv_so }{ lv_reason }: invoice, delivery and items are reversed in the background| ).
  ENDMETHOD.
  METHOD process_return.
    " [RETURN] ReturnOrder message = Shopify refund (refund_line_items stored as lines).
    " Creates a customer return WITH REFERENCE to the original sales order (CreateOrder, status S)
    " in the background: I_CustomerReturnTP needs COMMIT ENTITIES, not allowed in this action.
    " Return order type: zdb_ordtype_map channel SHOPIFY / method 'Return Order' (ReturnOrderType).
    " SO item: found by the mapped SAP product (zdb_matl_map, same as the create).
    IF order-SalesOrder IS NOT INITIAL.
      r = VALUE #( sales_order = order-SalesOrder status = c_status-skipped
                   message = |Return order { order-SalesOrder } already exists for this refund| ).
      RETURN.
    ENDIF.
    IF order-SoStatus = c_status-waiting AND order-SoMessage CP 'Return running*'.
      " already queued: never create a second return for the same refund
      r = VALUE #( status = c_status-waiting message = order-SoMessage ).
      RETURN.
    ENDIF.
    IF order-BaseSalesOrder IS INITIAL.
      r = VALUE #( status = c_status-waiting
                   message = `Waiting: the CreateOrder message has no sales order yet` ).
      RETURN.
    ENDIF.
    IF order-ReturnOrderType IS INITIAL.
      r = VALUE #( status = c_status-error
                   message = `Return order type mapping missing (zdb_ordtype_map SHOPIFY / Return Order)` ).
      RETURN.
    ENDIF.
    IF items IS INITIAL.
      r = VALUE #( status = c_status-error message = `Refund has no line items` ).
      RETURN.
    ENDIF.
    LOOP AT items INTO DATA(chk) WHERE Product IS INITIAL.
      r = VALUE #( status = c_status-error
                   message = |Material mapping missing for SKU { chk-Sku }| ).
      RETURN.
    ENDLOOP.

    " Refunded quantity per SAP product
    DATA lt_qty TYPE SORTED TABLE OF ty_qty WITH UNIQUE KEY product.
    LOOP AT items INTO DATA(it) WHERE LineItemQuantity > 0.
      ASSIGN lt_qty[ product = it-Product ] TO FIELD-SYMBOL(<q>).
      IF sy-subrc = 0.
        <q>-qty = <q>-qty + it-LineItemQuantity.
      ELSE.
        INSERT VALUE #( product = it-Product plant = it-Plant qty = it-LineItemQuantity ) INTO TABLE lt_qty.
      ENDIF.
    ENDLOOP.
    IF lt_qty IS INITIAL.
      r = VALUE #( status = c_status-error message = `Refund has no quantity to return` ).
      RETURN.
    ENDIF.

    " Items of the original sales order (not rejected)
    DATA(lv_vbeln) = CONV i_salesorder-salesorder(
                       |{ condense( CONV string( order-BaseSalesOrder ) ) ALPHA = IN WIDTH = 10 }| ).
    SELECT salesorderitem, product, orderquantity, orderquantityunit
      FROM i_salesorderitem
      WHERE salesorder = @lv_vbeln AND salesdocumentrjcnreason = @space
      ORDER BY salesorderitem
      INTO TABLE @DATA(lt_so_items).

    " Refund quantity -> SO item(s) of that product (spills to the next item if needed)
    DATA ls_job TYPE zcl_shopify_return_bgop=>ty_job.
    LOOP AT lt_qty INTO DATA(q).
      DATA(lv_open) = CONV decfloat34( q-qty ).
      LOOP AT lt_so_items INTO DATA(si) WHERE product = q-product.
        DATA(lv_take) = COND decfloat34( WHEN lv_open < si-orderquantity THEN lv_open
                                         ELSE si-orderquantity ).
        IF lv_take > 0.
          APPEND VALUE #( so_item  = si-salesorderitem
                          quantity = lv_take
                          unit     = si-orderquantityunit ) TO ls_job-items.
          lv_open = lv_open - lv_take.
        ENDIF.
        IF lv_open <= 0.
          EXIT.
        ENDIF.
      ENDLOOP.
      IF lv_open > 0.
        r = VALUE #( status = c_status-error
                     message = |Product { q-product }: refund quantity { q-qty } not open on SO { order-BaseSalesOrder }| ).
        RETURN.
      ENDIF.
    ENDLOOP.

    ls_job-id           = order-ShopifyOrderId.
    ls_job-updated_date = order-UpdatedDate.
    ls_job-updated_time = order-UpdatedTime.
    ls_job-sales_order  = order-BaseSalesOrder.
    ls_job-return_type  = order-ReturnOrderType.
    DELETE lcl_return_buffer=>gt_jobs WHERE id           = ls_job-id
                                        AND updated_date = ls_job-updated_date
                                        AND updated_time = ls_job-updated_time.
    APPEND ls_job TO lcl_return_buffer=>gt_jobs.

    r = VALUE #( status  = c_status-waiting
                 message = |Return running for SO { order-BaseSalesOrder } ({ order-ReturnOrderType }, { lines( ls_job-items ) } item(s)) in the background| ).
  ENDMETHOD.

  METHOD newer_change_exists.
    SELECT SINGLE @abap_true FROM zshopify_order
      WHERE id     = @order-ShopifyOrderId
        AND method IN ( @c_method-edit, @c_method-delete, @c_method-cancel )
        AND (    updated_date > @order-UpdatedDate
              OR ( updated_date = @order-UpdatedDate AND updated_time > @order-UpdatedTime ) )
      INTO @r.
  ENDMETHOD.
  METHOD so_error_text.
    DATA msg TYPE REF TO if_message.
    r = fallback.
    DATA(components) = VALUE string_table( ( `SALESORDERITEM` ) ( `SALESORDER` ) ).
    LOOP AT components INTO DATA(comp).
      ASSIGN COMPONENT comp OF STRUCTURE reported TO FIELD-SYMBOL(<tab>).
      IF sy-subrc <> 0.
        CONTINUE.
      ENDIF.
      LOOP AT <tab> ASSIGNING FIELD-SYMBOL(<row>).
        ASSIGN COMPONENT '%MSG' OF STRUCTURE <row> TO FIELD-SYMBOL(<msg>).
        IF sy-subrc <> 0.
          CONTINUE.
        ENDIF.
        msg = <msg>.
        IF msg IS BOUND.
          r = msg->get_text( ).
          RETURN.
        ENDIF.
      ENDLOOP.
    ENDLOOP.
  ENDMETHOD.

  METHOD deleteOrder.
    " POST .../ShopifyOrder/SAP__self.deleteOrder  { "ShopifyOrderId": "00000006923973001275" }
    " Staging only: status/message are set through the buffer here (so the save always runs),
    " the saver then switches method to 'DeleteOrder' for all rows of the ID.
    DATA lv_id TYPE zshopify_order-id.

    LOOP AT keys INTO DATA(key).
      DATA(lv_in) = condense( CONV string( key-%param-ShopifyOrderId ) ).

      IF lv_in IS INITIAL OR NOT matches( val = lv_in pcre = `\d+` ).
        APPEND VALUE #( %cid = key-%cid ) TO failed-shopifyorder.
        APPEND VALUE #( %cid = key-%cid
                        %msg = new_message_with_text( severity = if_abap_behv_message=>severity-error
                                                      text     = |Invalid Shopify order ID '{ lv_in }'| ) )
          TO reported-shopifyorder.
        CONTINUE.
      ENDIF.

      lv_id = lv_in.                       " numc: adds the leading zeros

      " All messages (order id + method + date + time) of this Shopify order
      SELECT DISTINCT id, method, updated_date, updated_time
        FROM zshopify_order
        WHERE id = @lv_id
        INTO TABLE @DATA(lt_msgs).
      IF lt_msgs IS INITIAL.
        APPEND VALUE #( %cid = key-%cid ) TO failed-shopifyorder.
        APPEND VALUE #( %cid = key-%cid
                        %msg = new_message_with_text( severity = if_abap_behv_message=>severity-error
                                                      text     = |Shopify order { lv_in } not found| ) )
          TO reported-shopifyorder.
        CONTINUE.
      ENDIF.

      " Status / message through the transactional buffer -> guarantees save_modified runs
      MODIFY ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE
        ENTITY ShopifyOrder
          UPDATE FIELDS ( SoStatus SoMessage )
          WITH VALUE #( FOR m IN lt_msgs
                        ( ShopifyOrderId = m-id
                          Method         = m-method
                          UpdatedDate    = m-updated_date
                          UpdatedTime    = m-updated_time
                          SoStatus       = c_status-skipped
                          SoMessage      = `Deleted in Shopify - no SAP action` ) ).

      " Method switch is done by the saver (keys cannot be changed through EML)
      APPEND lv_id TO lcl_delete_buffer=>gt_ids.

      APPEND VALUE #( %cid = key-%cid
                      %msg = new_message_with_text( severity = if_abap_behv_message=>severity-success
                                                    text     = |Shopify order { lv_in } marked as DeleteOrder| ) )
        TO reported-shopifyorder.
    ENDLOOP.
  ENDMETHOD.

  METHOD cancelOrder.
    " POST .../ShopifyOrder/SAP__self.cancelOrder  { "ShopifyOrderId": "6923932696635" }
    " No status checks: works before and after the sales order exists.
    DATA lv_id   TYPE zshopify_order-id.
    DATA outcome TYPE ty_outcome.

    LOOP AT keys INTO DATA(key).
      DATA(lv_in) = condense( CONV string( key-%param-ShopifyOrderId ) ).

      IF lv_in IS INITIAL OR NOT matches( val = lv_in pcre = `\d+` ).
        APPEND VALUE #( %cid = key-%cid ) TO failed-shopifyorder.
        APPEND VALUE #( %cid = key-%cid
                        %msg = new_message_with_text( severity = if_abap_behv_message=>severity-error
                                                      text     = |Invalid Shopify order ID '{ lv_in }'| ) )
          TO reported-shopifyorder.
        CONTINUE.
      ENDIF.

      lv_id = lv_in.                       " numc: adds the leading zeros

      " All messages (order id + method + date + time) of this Shopify order
      SELECT DISTINCT id, method, updated_date, updated_time
        FROM zshopify_order
        WHERE id = @lv_id
        INTO TABLE @DATA(lt_msgs).
      IF lt_msgs IS INITIAL.
        APPEND VALUE #( %cid = key-%cid ) TO failed-shopifyorder.
        APPEND VALUE #( %cid = key-%cid
                        %msg = new_message_with_text( severity = if_abap_behv_message=>severity-error
                                                      text     = |Shopify order { lv_in } not found| ) )
          TO reported-shopifyorder.
        CONTINUE.
      ENDIF.

      " Reject the SO items (if there is an SO)
      outcome = cancel_so( id = lv_id ).

      " Status / message on every message of the ID (also guarantees save_modified runs).
      " The sales order number stays (the saver never blanks it).
      MODIFY ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE
        ENTITY ShopifyOrder
          UPDATE FIELDS ( SoStatus SoMessage )
          WITH VALUE #( FOR m IN lt_msgs
                        ( ShopifyOrderId = m-id
                          Method         = m-method
                          UpdatedDate    = m-updated_date
                          UpdatedTime    = m-updated_time
                          SoStatus       = outcome-status
                          SoMessage      = outcome-message ) ).

      " Method switch to 'CancelOrder' is done by the saver (keys cannot be changed through EML)
      APPEND lv_id TO lcl_cancel_buffer=>gt_ids.

      " SAP refused: cancel is still saved, caller gets a warning with SAP's reason
      APPEND VALUE #( %cid = key-%cid
                      %msg = new_message_with_text(
                               severity = COND #( WHEN outcome-status = c_status-error
                                                  THEN if_abap_behv_message=>severity-warning
                                                  ELSE if_abap_behv_message=>severity-success )
                               text     = |Shopify order { lv_in }: { outcome-message }| ) )
        TO reported-shopifyorder.
    ENDLOOP.
  ENDMETHOD.

  METHOD editOrder.
    TYPES tt_db TYPE STANDARD TABLE OF zshopify_order WITH EMPTY KEY.
    DATA lv_id    TYPE zshopify_order-id.
    DATA lv_so    TYPE zshopify_order-sales_order.
    DATA lv_max   TYPE zshopify_order-line_item_id.
    DATA lv_error TYPE string.
    DATA lt_db    TYPE tt_db.        " rows to write (changed + new)
    DATA lt_view  TYPE STANDARD TABLE OF zi_shopify_item_mapping WITH EMPTY KEY.
    DATA lt_tgt   TYPE tt_items.     " complete target state for the sales order
    DATA ls_row   TYPE zshopify_order.
    DATA lv_matnr TYPE zdb_matl_map-sap_matnr.
    DATA lv_first TYPE abap_bool.
    DATA lv_plant TYPE zi_shopify_item_mapping-Plant.
    DATA lv_qty   TYPE zshopify_order-line_item_quantity.
    DATA lv_msg   TYPE string.
    DATA outcome  TYPE ty_outcome.

    LOOP AT keys INTO DATA(key).
      CLEAR: lv_id, lv_so, lv_max, lv_error, lt_db, lt_view, lt_tgt, outcome, lv_plant, lv_msg.
      DATA(lv_in) = condense( CONV string( key-%param-ShopifyOrderId ) ).

      " ---- 1. Checks ------------------------------------------------------------------
      IF lv_in IS INITIAL OR NOT matches( val = lv_in pcre = `\d+` ).
        lv_error = |Invalid Shopify order ID '{ lv_in }'|.
      ELSEIF key-%param-_items IS INITIAL.
        lv_error = `No items sent (_Items is empty)`.
      ELSE.
        lv_id = lv_in.                                       " numc: adds leading zeros
        SELECT * FROM zshopify_order WHERE id = @lv_id INTO TABLE @DATA(lt_all).
        IF lt_all IS INITIAL.
          lv_error = |Shopify order { lv_in } not found|.
        ELSEIF line_exists( lt_all[ method = c_method-delete ] ).
          lv_error = |Shopify order { lv_in } is deleted (DeleteOrder); it cannot be edited|.
        ELSEIF NOT line_exists( lt_all[ method = c_method-create ] ).
          lv_error = |Shopify order { lv_in } has no CreateOrder record|.
        ELSE.
          LOOP AT key-%param-_items INTO DATA(chk).
            IF chk-sku IS INITIAL OR chk-quantity < 0.
              lv_error = `Every item needs a SKU and a quantity of 0 or more`.
              EXIT.
            ENDIF.
            IF REDUCE i( INIT n = 0 FOR x IN key-%param-_items WHERE ( sku = chk-sku ) NEXT n = n + 1 ) > 1.
              lv_error = |SKU { chk-sku } is sent twice; send it once with the total quantity|.
              EXIT.
            ENDIF.
          ENDLOOP.
        ENDIF.
      ENDIF.

      " ---- 2. The CreateOrder message to edit (latest one, if there are several) --------
      IF lv_error IS INITIAL.
        SORT lt_all BY updated_date DESCENDING updated_time DESCENDING line_item_id ASCENDING.
        DATA(ls_hdr) = lt_all[ method = c_method-create ].
        DATA(lt_msg) = VALUE tt_db( FOR m IN lt_all
                                    WHERE ( method       = ls_hdr-method
                                        AND updated_date = ls_hdr-updated_date
                                        AND updated_time = ls_hdr-updated_time ) ( m ) ).
        LOOP AT lt_msg INTO ls_row.
          IF ls_row-line_item_id > lv_max.
            lv_max = ls_row-line_item_id.
          ENDIF.
          IF ls_row-sales_order IS NOT INITIAL.
            lv_so = ls_row-sales_order.
          ENDIF.
        ENDLOOP.

        " Same lines as the SAP mapping sees them (Product / Plant)
        SELECT * FROM zi_shopify_item_mapping
          WHERE ShopifyOrderId = @ls_hdr-id
            AND Method         = @ls_hdr-method
            AND UpdatedDate    = @ls_hdr-updated_date
            AND UpdatedTime    = @ls_hdr-updated_time
          INTO TABLE @lt_view.
        lt_tgt = CORRESPONDING #( lt_view ).
        lv_plant = VALUE #( lt_view[ 1 ]-Plant OPTIONAL ).

        " ---- 3. Apply the request to the rows -------------------------------------------
        LOOP AT key-%param-_items INTO DATA(it).
          IF line_exists( lt_msg[ sku = it-sku ] ).
            " Existing SKU: first line gets the new total, any further line of the same SKU -> 0
            lv_first = abap_true.
            LOOP AT lt_msg ASSIGNING FIELD-SYMBOL(<r>) WHERE sku = it-sku.
              lv_qty = COND #( WHEN lv_first = abap_true THEN it-quantity ELSE 0 ).
              lv_first = abap_false.
              IF <r>-line_item_quantity <> lv_qty.
                <r>-line_item_quantity        = lv_qty.
                <r>-line_item_fulfillable_qty = lv_qty.
                APPEND <r> TO lt_db.
                ASSIGN lt_tgt[ Uuid = <r>-uuid ] TO FIELD-SYMBOL(<t>).
                IF sy-subrc = 0.
                  <t>-LineItemQuantity = lv_qty.
                ENDIF.
              ENDIF.
            ENDLOOP.
          ELSEIF it-quantity > 0.
            " New SKU: new line in the SAME CreateOrder message
            CLEAR lv_matnr.
            SELECT SINGLE sap_matnr FROM zdb_matl_map
              WHERE channel = 'SHOPIFY' AND channel_matnr = @it-sku
              INTO @lv_matnr.
            IF lv_matnr IS INITIAL.
              lv_error = |No material mapping (zdb_matl_map) for SKU { it-sku }|.
              EXIT.
            ENDIF.
            ls_row = lt_msg[ 1 ].                               " order/customer/address data
            TRY.
                ls_row-uuid = cl_system_uuid=>create_uuid_x16_static( ).
              CATCH cx_uuid_error.
                lv_error = `UUID could not be created`.
                EXIT.
            ENDTRY.
            lv_max = lv_max + 1.
            ls_row-line_item_id              = lv_max.
            ls_row-sku                       = it-sku.
            ls_row-line_item_quantity        = it-quantity.
            ls_row-line_item_fulfillable_qty = it-quantity.
            CLEAR: ls_row-product_id, ls_row-current_total_price, ls_row-current_total_discounts.
            APPEND ls_row TO lt_db.
            APPEND ls_row TO lt_msg.
            APPEND VALUE #( Uuid             = ls_row-uuid
                            ShopifyOrderId   = ls_row-id
                            Sku              = it-sku
                            Product          = lv_matnr
                            Plant            = lv_plant
                            LineItemQuantity = it-quantity ) TO lt_tgt.
          ENDIF.                                                " new SKU with 0 -> nothing to do
        ENDLOOP.
      ENDIF.

      IF lv_error IS NOT INITIAL.
        APPEND VALUE #( %cid = key-%cid ) TO failed-shopifyorder.
        APPEND VALUE #( %cid = key-%cid
                        %msg = new_message_with_text( severity = if_abap_behv_message=>severity-error
                                                      text     = lv_error ) ) TO reported-shopifyorder.
        CONTINUE.
      ENDIF.

      IF lt_db IS INITIAL.
        APPEND VALUE #( %cid = key-%cid
                        %msg = new_message_with_text( severity = if_abap_behv_message=>severity-information
                                                      text     = |Order { lv_in }: quantities already as sent, nothing changed| ) )
          TO reported-shopifyorder.
        CONTINUE.
      ENDIF.

      " ---- 4. (B) Change the sales order - leave out by setting c_edit_changes_so = abap_false
      IF c_edit_changes_so = abap_true AND lv_so IS NOT INITIAL.
        outcome = change_so_items( sales_order = lv_so items = lt_tgt ).
        IF outcome-status = c_status-error.
          " SO not changed -> staging rows not changed either
          APPEND VALUE #( %cid = key-%cid ) TO failed-shopifyorder.
          APPEND VALUE #( %cid = key-%cid
                          %msg = new_message_with_text( severity = if_abap_behv_message=>severity-error
                                                        text     = outcome-message ) ) TO reported-shopifyorder.
          CONTINUE.
        ENDIF.
      ENDIF.

      " ---- 5. Staging rows -> saver;  status/message on the CreateOrder message (also triggers the save)
      APPEND LINES OF lt_db TO lcl_edit_buffer=>gt_rows.

      IF lv_so IS INITIAL.
        lv_msg = |Edited { lines( lt_db ) } line(s); no sales order yet|.
        MODIFY ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE
          ENTITY ShopifyOrder
            UPDATE FIELDS ( SoMessage )
            WITH VALUE #( ( ShopifyOrderId = ls_hdr-id
                            Method         = ls_hdr-method
                            UpdatedDate    = ls_hdr-updated_date
                            UpdatedTime    = ls_hdr-updated_time
                            SoMessage      = lv_msg ) ).
      ELSE.
        lv_msg = COND #( WHEN c_edit_changes_so = abap_true THEN |Edited: { outcome-message }|
                         ELSE |Edited { lines( lt_db ) } line(s) in staging only; SO { lv_so } NOT changed| ).
        MODIFY ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE
          ENTITY ShopifyOrder
            UPDATE FIELDS ( SoStatus SoMessage )
            WITH VALUE #( ( ShopifyOrderId = ls_hdr-id
                            Method         = ls_hdr-method
                            UpdatedDate    = ls_hdr-updated_date
                            UpdatedTime    = ls_hdr-updated_time
                            SoStatus       = c_status-success
                            SoMessage      = lv_msg ) ).
      ENDIF.

      APPEND VALUE #( %cid = key-%cid
                      %msg = new_message_with_text( severity = if_abap_behv_message=>severity-success
                                                    text     = |Order { lv_in }: { lv_msg }| ) )
        TO reported-shopifyorder.
    ENDLOOP.
  ENDMETHOD.




ENDCLASS.

"======================================================================================
" ITEM HANDLER: feature control (no edits once a sales order exists) + line check
"======================================================================================
CLASS lhc_shopifyorderitem DEFINITION INHERITING FROM cl_abap_behavior_handler.
  PRIVATE SECTION.
    METHODS get_instance_features FOR INSTANCE FEATURES
      IMPORTING keys REQUEST requested_features FOR ShopifyOrderItem RESULT result.
    METHODS checkLine FOR VALIDATE ON SAVE
      IMPORTING keys FOR ShopifyOrderItem~checkLine.
ENDCLASS.

CLASS lhc_shopifyorderitem IMPLEMENTATION.

  METHOD get_instance_features.
    READ ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE
      ENTITY ShopifyOrderItem BY \_Header
        FIELDS ( SalesOrder ) WITH CORRESPONDING #( keys )
      RESULT DATA(headers)
      LINK DATA(links).

    LOOP AT keys INTO DATA(k).
      DATA(lv_ctrl) = if_abap_behv=>fc-o-enabled.
      READ TABLE links INTO DATA(link) WITH KEY source-%tky = k-%tky.
      IF sy-subrc = 0.
        READ TABLE headers INTO DATA(hdr) WITH KEY %tky = link-target-%tky.
        IF sy-subrc = 0 AND hdr-SalesOrder IS NOT INITIAL.
          lv_ctrl = if_abap_behv=>fc-o-disabled.
        ENDIF.
      ENDIF.
      APPEND VALUE #( %tky    = k-%tky
                      %update = lv_ctrl
                      %delete = lv_ctrl ) TO result.
    ENDLOOP.
  ENDMETHOD.

  METHOD checkLine.
    READ ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE
      ENTITY ShopifyOrderItem
        FIELDS ( Sku LineItemQuantity ) WITH CORRESPONDING #( keys )
      RESULT DATA(lines).

    LOOP AT lines INTO DATA(l) WHERE Sku IS INITIAL OR LineItemQuantity < 0.
      APPEND VALUE #( %tky = l-%tky ) TO failed-shopifyorderitem.
      APPEND VALUE #( %tky = l-%tky
                      %msg = new_message_with_text(
                               severity = if_abap_behv_message=>severity-error
                               text     = COND string( WHEN l-Sku IS INITIAL THEN `SKU is required`
                                                       ELSE `Quantity cannot be negative` ) )
                      %element-LineItemQuantity = if_abap_behv=>mk-on )
        TO reported-shopifyorderitem.
    ENDLOOP.
  ENDMETHOD.

ENDCLASS.


"======================================================================================
" SAVER: writes every changed header field to ALL lines of that order message.
" Used both by external PATCH (update) and by processOrder (status fields).
" Required because the BDEF says "with unmanaged save".
"======================================================================================
CLASS lsc_zi_shopify_hdr_mapping DEFINITION INHERITING FROM cl_abap_behavior_saver.
  PROTECTED SECTION.
    METHODS save_modified REDEFINITION.

    METHODS cleanup_finalize REDEFINITION.
  PRIVATE SECTION.
    TYPES: BEGIN OF ty_map,
             element TYPE string,   " CDS element in ZI_SHOPIFY_HDR_MAPPING
             column  TYPE string,   " column in zshopify_order
           END OF ty_map,
           tt_map TYPE STANDARD TABLE OF ty_map WITH EMPTY KEY.
    "! Header fields that may be written back (editable ones + action status fields)
    METHODS field_map RETURNING VALUE(rt_map) TYPE tt_map.
ENDCLASS.

CLASS lsc_zi_shopify_hdr_mapping IMPLEMENTATION.


  METHOD field_map.
    rt_map = VALUE #(
      ( element = `BILLINGNAME`          column = `BILLING_NAME` )
      ( element = `BILLINGADDRESS1`      column = `BILLING_ADDRESS1` )
      ( element = `BILLINGCITY`          column = `BILLING_CITY` )
      ( element = `BILLINGZIP`           column = `BILLING_ZIP` )
      ( element = `BILLINGPROVINCECODE`  column = `BILLING_PROVINCE_CODE` )
      ( element = `BILLINGCOUNTRYCODE`   column = `BILLING_COUNTRY_CODE` )
      ( element = `BILLINGPHONE`         column = `BILLING_PHONE` )
      ( element = `SHIPPINGNAME`         column = `SHIPPING_NAME` )
      ( element = `SHIPPINGADDRESS1`     column = `SHIPPING_ADDRESS1` )
      ( element = `SHIPPINGCITY`         column = `SHIPPING_CITY` )
      ( element = `SHIPPINGZIP`          column = `SHIPPING_ZIP` )
      ( element = `SHIPPINGPROVINCECODE` column = `SHIPPING_PROVINCE_CODE` )
      ( element = `SHIPPINGCOUNTRYCODE`  column = `SHIPPING_COUNTRY_CODE` )
      ( element = `SHIPPINGPHONE`        column = `SHIPPING_PHONE` )
      ( element = `CUSTDEFNAME`          column = `CUST_DEF_NAME` )
      ( element = `CUSTDEFADDRESS1`      column = `CUST_DEF_ADDRESS1` )
      ( element = `CUSTDEFCITY`          column = `CUST_DEF_CITY` )
      ( element = `CUSTDEFZIP`           column = `CUST_DEF_ZIP` )
      ( element = `CUSTDEFPROVINCECODE`  column = `CUST_DEF_PROVINCE_CODE` )
      ( element = `CUSTDEFCOUNTRYCODE`   column = `CUST_DEF_COUNTRY_CODE` )
      ( element = `CUSTDEFPHONE`         column = `CUST_DEF_PHONE` )
      ( element = `CUSTOMEREMAIL`        column = `CUSTOMER_EMAIL` )
      ( element = `CUSTOMERPHONE`        column = `CUSTOMER_PHONE` )
      ( element = `TAGS`                 column = `TAGS` )
      ( element = `FINALSTATUS`          column = `FINAL_STATUS` )
      ( element = `SALESORDER`           column = `SALES_ORDER` )
      ( element = `SOSTATUS`             column = `SO_STATUS` )
      ( element = `SOMESSAGE`            column = `SO_MESSAGE` ) ).
  ENDMETHOD.

  METHOD save_modified.
    " ================= EDIT BY ID: changed + new rows of the CreateOrder message =================
    " First, so the header loop below writes status/message onto new lines as well.
    IF lcl_edit_buffer=>gt_rows IS NOT INITIAL.
      MODIFY zshopify_order FROM TABLE @lcl_edit_buffer=>gt_rows.
      CLEAR lcl_edit_buffer=>gt_rows.
    ENDIF.

    " ================= ITEMS =================
    " ---- New lines: POST .../ShopifyOrder(keys)/_Item -------------------------------------
    "      Header data is copied from an existing line of the same order message;
    "      line_item_id = highest of that message + 1 (stays above the header's first line).
    LOOP AT create-shopifyorderitem INTO DATA(new).
      SELECT * FROM zshopify_order
        WHERE id           = @new-ShopifyOrderId
          AND method       = @new-Method
          AND updated_date = @new-UpdatedDate
          AND updated_time = @new-UpdatedTime
        ORDER BY line_item_id DESCENDING
        INTO TABLE @DATA(lt_tpl)
        UP TO 1 ROWS.
      IF lt_tpl IS INITIAL.
        CONTINUE.
      ENDIF.

      DATA(ls_new) = lt_tpl[ 1 ].
      ls_new-uuid                      = new-Uuid.
      ls_new-line_item_id              = ls_new-line_item_id + 1.
      ls_new-sku                       = new-Sku.
      ls_new-product_id                = new-ProductId.
      ls_new-location_id               = COND #( WHEN new-LocationId IS NOT INITIAL
                                                 THEN new-LocationId ELSE ls_new-location_id ).
      ls_new-line_item_quantity        = new-LineItemQuantity.
      ls_new-line_item_fulfillable_qty = new-LineItemQuantity.
      " Line price/discount come from the request (ZSEL/ZDIS), never from the template line
      ls_new-current_total_price       = new-CurrentTotalPrice.
      ls_new-current_total_discounts   = new-CurrentTotalDiscounts.
      INSERT zshopify_order FROM @ls_new.
    ENDLOOP.

    " ---- Changed lines: PATCH .../ShopifyOrderItem(Uuid=...) ------------------------------
    LOOP AT update-shopifyorderitem INTO DATA(iu).
      SELECT SINGLE * FROM zshopify_order WHERE uuid = @iu-Uuid INTO @DATA(ls_line).
      IF sy-subrc <> 0.
        CONTINUE.
      ENDIF.
      IF iu-%control-LineItemQuantity = if_abap_behv=>mk-on.
        ls_line-line_item_quantity = iu-LineItemQuantity.
      ENDIF.
      IF iu-%control-LineItemFulfillableQty = if_abap_behv=>mk-on.
        ls_line-line_item_fulfillable_qty = iu-LineItemFulfillableQty.
      ENDIF.
      IF iu-%control-CurrentTotalPrice = if_abap_behv=>mk-on.
        ls_line-current_total_price = iu-CurrentTotalPrice.
      ENDIF.
      IF iu-%control-CurrentTotalDiscounts = if_abap_behv=>mk-on.
        ls_line-current_total_discounts = iu-CurrentTotalDiscounts.
      ENDIF.
      UPDATE zshopify_order FROM @ls_line.
    ENDLOOP.

    " ---- Removed lines: DELETE .../ShopifyOrderItem(Uuid=...) ----------------------------
    LOOP AT delete-shopifyorderitem INTO DATA(del).
      DELETE FROM zshopify_order WHERE uuid = @del-Uuid.
    ENDLOOP.

    " ================= HEADER =================
    DATA(lt_map) = field_map( ).
    DATA lt_rows TYPE STANDARD TABLE OF zshopify_order WITH EMPTY KEY.

    LOOP AT update-shopifyorder INTO DATA(upd).
      " All lines of this order message
      SELECT * FROM zshopify_order
        WHERE id           = @upd-ShopifyOrderId
          AND method       = @upd-Method
          AND updated_date = @upd-UpdatedDate
          AND updated_time = @upd-UpdatedTime
        INTO TABLE @lt_rows.
      IF lt_rows IS INITIAL.
        CONTINUE.
      ENDIF.

      " Copy only the fields flagged in %control
      LOOP AT lt_map INTO DATA(map).
        ASSIGN COMPONENT map-element OF STRUCTURE upd-%control TO FIELD-SYMBOL(<flag>).
        IF sy-subrc <> 0 OR <flag> <> if_abap_behv=>mk-on.
          CONTINUE.
        ENDIF.
        ASSIGN COMPONENT map-element OF STRUCTURE upd TO FIELD-SYMBOL(<new>).
        IF sy-subrc <> 0.
          CONTINUE.
        ENDIF.
        " Never blank out a sales order number that is already stored
        IF map-element = `SALESORDER` AND <new> IS INITIAL.
          CONTINUE.
        ENDIF.
        LOOP AT lt_rows ASSIGNING FIELD-SYMBOL(<row>).
          ASSIGN COMPONENT map-column OF STRUCTURE <row> TO FIELD-SYMBOL(<col>).
          IF sy-subrc = 0.
            <col> = <new>.
          ENDIF.
        ENDLOOP.
      ENDLOOP.

      UPDATE zshopify_order FROM TABLE @lt_rows.
    ENDLOOP.

    " ================= DELETE (staging only) =================
    " Runs LAST: the header loop above still finds the rows under their old method.
    LOOP AT lcl_delete_buffer=>gt_ids INTO DATA(lv_del_id).
      UPDATE zshopify_order
        SET method     = 'DeleteOrder',
            so_status  = 'X',
            so_message = 'Deleted in Shopify - no SAP action'
        WHERE id = @lv_del_id.
    ENDLOOP.
    CLEAR lcl_delete_buffer=>gt_ids.

    " ================= CANCEL =================
    " Also LAST: status/message were written above under the old method; now switch the method.
    LOOP AT lcl_cancel_buffer=>gt_ids INTO DATA(lv_can_id).
      UPDATE zshopify_order
        SET method = 'CancelOrder'
        WHERE id = @lv_can_id.
    ENDLOOP.
    CLEAR lcl_cancel_buffer=>gt_ids.

    " ================= [CANCEL-BG] start the reversal in the background =================
    " Registered here, executed by bgPF only after this LUW is committed.
    LOOP AT lcl_cancel_buffer=>gt_jobs INTO DATA(ls_job).
      DATA(lv_bgerr) = zcl_shopify_cancel_bgop=>start( iv_id          = ls_job-id
                                                       iv_sales_order = ls_job-sales_order ).
      IF lv_bgerr IS NOT INITIAL.
        DATA(lv_bgmsg) = CONV zshopify_order-so_message( |Cancel could not be started: { lv_bgerr }| ).
        UPDATE zshopify_order
          SET so_status  = 'E',
              so_message = @lv_bgmsg
          WHERE id = @ls_job-id AND method = 'CancelOrder'.
      ENDIF.
    ENDLOOP.
    CLEAR lcl_cancel_buffer=>gt_jobs.

    " ================= [RETURN] create the customer returns in the background =================
    " Registered here, executed by bgPF only after this LUW is committed.
    LOOP AT lcl_return_buffer=>gt_jobs INTO DATA(ls_ret).
      DATA(lv_reterr) = zcl_shopify_return_bgop=>start( ls_ret ).
      IF lv_reterr IS NOT INITIAL.
        DATA(lv_retmsg) = CONV zshopify_order-so_message( |Return could not be started: { lv_reterr }| ).
        UPDATE zshopify_order
          SET so_status  = 'E',
              so_message = @lv_retmsg
          WHERE id           = @ls_ret-id
            AND method       = 'ReturnOrder'
            AND updated_date = @ls_ret-updated_date
            AND updated_time = @ls_ret-updated_time.
      ENDIF.
    ENDLOOP.
    CLEAR lcl_return_buffer=>gt_jobs.
  ENDMETHOD.



  METHOD cleanup_finalize.
    CLEAR lcl_delete_buffer=>gt_ids.
    CLEAR lcl_edit_buffer=>gt_rows.
    CLEAR lcl_cancel_buffer=>gt_ids.
    CLEAR lcl_cancel_buffer=>gt_jobs.            " [CANCEL-BG]
    CLEAR lcl_return_buffer=>gt_jobs.            " [RETURN]
  ENDMETHOD.

ENDCLASS.

