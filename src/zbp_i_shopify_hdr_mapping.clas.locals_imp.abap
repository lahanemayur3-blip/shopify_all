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
"  12. (28.12) [EDIT-V2] editOrder for Shopify's order_edit webhook (CPI maps it):
"      - items found by Shopify line item id (LineItemId) + Delta (change, not total);
"        new lines keep the REAL Shopify line item id; unknown id -> CPI must send Sku
"      - repeated webhook (same EditId) is ignored (table ZSHOPIFY_EDT_LOG)
"      - old format (Sku + Quantity = new total) still works
"      - sales order items matched by SKU (customer material), one SO item per SKU, new
"        items with MaterialByCustomer + optional ZSEL / ZDIS (from file 36)
"      All changes for this point are marked [EDIT-V2].
"  13. (28.12) [EDIT-V2b] change_so_items: new SO items are created BEFORE their ZSEL / ZDIS
"      price elements in the same EML statement (price first caused the short dump).
"  14. (29.12) [EDIT-V2c] price / discount of EXISTING sales order items are updated too:
"      ZSEL / ZDIS of the kept item get the Price / Discount of the order line (when not 0).
"      The filled condition line is changed; if the item has none, it is created.
"  15. (29.12) [UPDATE-API] static action updateOrder: name / address / phone / e-mail of
"      sold-to (CustDef*) and bill-to (Billing*) in ONE call: sales order first, then the
"      CreateOrder rows. Empty fields keep the old value. Only changed fields are sent to SAP.
"      Sold-to OK + bill-to failed: only the sold-to fields are stored, status E.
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
    " [EDIT-V2] processed Shopify order_edit ids (duplicate webhook protection)
    CLASS-DATA gt_log  TYPE STANDARD TABLE OF zshopify_edt_log WITH EMPTY KEY.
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
      c_edit_changes_so TYPE abap_bool VALUE abap_true,   " editOrder also changes the sales order
      c_cond_sel        TYPE c LENGTH 4 VALUE 'ZSEL',     " [EDIT-V2] item price    (same as create)
      c_cond_dis        TYPE c LENGTH 4 VALUE 'ZDIS'.     " [EDIT-V2] item discount (same as create)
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
    METHODS updateOrder FOR MODIFY                                     " [UPDATE-API]
      IMPORTING keys FOR ACTION ShopifyOrder~updateOrder.
    METHODS cancel_so IMPORTING id       TYPE zshopify_order-id
                                reason   TYPE clike OPTIONAL
                      RETURNING VALUE(r) TYPE ty_outcome.
    METHODS process_change IMPORTING order TYPE ty_order items TYPE tt_items
                           RETURNING VALUE(r) TYPE ty_outcome.
    METHODS change_so_items IMPORTING sales_order TYPE clike
                                      items       TYPE tt_items
                                      full        TYPE abap_bool DEFAULT abap_false   " [EDIT-V2]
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

  " [EDIT-V2] whole method from file 36: SO items matched by SKU
  METHOD change_so_items.
    " Sales order items are matched by SKU (customer material number = MaterialByCustomer),
    " the same way create builds them: one SO item per SKU.
    "   full = abap_true  (editOrder)      : items = COMPLETE line list of the order; open SO items
    "                                        that belong to no SKU of the order are rejected
    "   full = abap_false (EditOrder record): only the SKUs sent are touched
    TYPES: BEGIN OF ty_tgt,
             sku      TYPE c LENGTH 35,
             product  TYPE c LENGTH 40,
             plant    TYPE c LENGTH 4,
             qty      TYPE decfloat34,
             price    TYPE decfloat34,
             discount TYPE decfloat34,
           END OF ty_tgt.
    DATA target    TYPE STANDARD TABLE OF ty_tgt WITH EMPTY KEY.
    DATA additions TYPE STANDARD TABLE OF ty_tgt WITH EMPTY KEY.
    DATA claimed   TYPE SORTED TABLE OF string WITH UNIQUE KEY table_line.
    DATA lv_vbeln  TYPE i_salesordertp-SalesOrder.
    DATA first     TYPE abap_bool.
    DATA lv_noprc  TYPE i.

    LOOP AT items INTO DATA(chk) WHERE Product IS INITIAL OR Plant IS INITIAL.
      r = VALUE #( sales_order = sales_order status = c_status-error
                   message = |Material or plant mapping missing for SKU { chk-Sku }| ).
      RETURN.
    ENDLOOP.

    " Target state per SKU (a SKU on several lines -> quantities added up)
    LOOP AT items INTO DATA(it).
      READ TABLE target ASSIGNING FIELD-SYMBOL(<t>) WITH KEY sku = it-Sku.
      IF sy-subrc = 0.
        <t>-qty = <t>-qty + it-LineItemQuantity.
        IF <t>-price = 0.
          <t>-price    = CONV decfloat34( it-CurrentTotalPrice ).
          <t>-discount = CONV decfloat34( it-CurrentTotalDiscounts ).
        ENDIF.
      ELSE.
        APPEND VALUE #( sku      = it-Sku
                        product  = it-Product
                        plant    = it-Plant
                        qty      = it-LineItemQuantity
                        price    = CONV decfloat34( it-CurrentTotalPrice )
                        discount = CONV decfloat34( it-CurrentTotalDiscounts ) ) TO target.
      ENDIF.
    ENDLOOP.

    " I_SalesOrderTP needs the internal number with leading zeros (74 -> 0000000074)
    lv_vbeln = |{ condense( CONV string( sales_order ) ) ALPHA = IN WIDTH = 10 }|.
    READ ENTITIES OF i_salesordertp
      ENTITY SalesOrder
        FIELDS ( TransactionCurrency )
        WITH VALUE #( ( SalesOrder = lv_vbeln ) )
        RESULT DATA(so_hdr)
      ENTITY SalesOrder BY \_Item
        FIELDS ( Product MaterialByCustomer RequestedQuantity SalesDocumentRjcnReason )
        WITH VALUE #( ( SalesOrder = lv_vbeln ) )
        RESULT DATA(so_items)
      FAILED DATA(read_failed).
    IF read_failed IS NOT INITIAL OR so_hdr IS INITIAL.
      r = VALUE #( sales_order = sales_order status = c_status-error
                   message = |Sales order { sales_order } could not be read| ).
      RETURN.
    ENDIF.
    SORT so_items BY SalesOrderItem.
    DATA(lv_curr) = so_hdr[ 1 ]-TransactionCurrency.

    " [EDIT-V2c] current price elements of all items (to change ZSEL / ZDIS of kept items)
    READ ENTITIES OF i_salesordertp
      ENTITY SalesOrderItem BY \_ItemPricingElement
        FIELDS ( ConditionType ConditionRateAmount )
        WITH VALUE #( FOR s0 IN so_items ( %tky = s0-%tky ) )
        RESULT DATA(so_prices)
      FAILED DATA(prc_failed).

    DATA updates    TYPE TABLE FOR UPDATE i_salesordertp\\SalesOrderItem.
    DATA cand       LIKE so_items.
    DATA new_prices TYPE TABLE FOR CREATE i_salesordertp\\SalesOrderItem\_ItemPricingElement.
    " [EDIT-V2c][CHECK] entity alias of the price element in the I_SalesOrderTP BDEF
    DATA price_upd  TYPE TABLE FOR UPDATE i_salesordertp\\SalesOrderItemPricingElement.
    DATA lv_pcnt    TYPE i.

    LOOP AT target INTO DATA(t).
      " a) open SO items that carry this SKU
      cand = VALUE #( FOR s IN so_items WHERE ( MaterialByCustomer = t-sku AND SalesDocumentRjcnReason IS INITIAL ) ( s ) ).
      " b) none: one old open item WITHOUT SKU and with the same material (made before this fix)
      IF cand IS INITIAL.
        LOOP AT so_items INTO DATA(old) WHERE MaterialByCustomer IS INITIAL
                                          AND Product = t-product
                                          AND SalesDocumentRjcnReason IS INITIAL.
          IF NOT line_exists( claimed[ table_line = CONV string( old-SalesOrderItem ) ] ).
            APPEND old TO cand.
            EXIT.
          ENDIF.
        ENDLOOP.
      ENDIF.

      first = abap_true.
      LOOP AT cand INTO DATA(si).
        INSERT CONV string( si-SalesOrderItem ) INTO TABLE claimed.
        IF first = abap_true AND t-qty > 0.
          " keep this item: new quantity, and fill the SKU if it is missing
          IF si-RequestedQuantity <> t-qty OR si-MaterialByCustomer IS INITIAL.
            APPEND VALUE #( %tky                        = si-%tky
                            RequestedQuantity           = t-qty
                            MaterialByCustomer          = t-sku
                            %control-RequestedQuantity  = if_abap_behv=>mk-on
                            %control-MaterialByCustomer = COND #( WHEN si-MaterialByCustomer IS INITIAL
                                                                  THEN if_abap_behv=>mk-on
                                                                  ELSE if_abap_behv=>mk-off ) ) TO updates.
          ENDIF.
          " [EDIT-V2c] price (ZSEL) and discount (ZDIS) of this item, when sent (not 0)
          DO 2 TIMES.
            DATA(lv_ctype) = COND string( WHEN sy-index = 1 THEN c_cond_sel ELSE c_cond_dis ).
            DATA(lv_amt)   = COND decfloat34( WHEN sy-index = 1 THEN t-price ELSE t-discount ).
            IF lv_amt = 0.
              CONTINUE.
            ENDIF.
            " the filled condition line of that type; else the first (empty) one
            CLEAR lv_pcnt.
            DATA(lv_found) = abap_false.
            LOOP AT so_prices INTO DATA(pe)
                 WHERE SalesOrder = si-SalesOrder AND SalesOrderItem = si-SalesOrderItem
                   AND ConditionType = lv_ctype.
              IF pe-ConditionRateAmount <> 0 OR lv_found = abap_false.
                DATA(pe_use) = pe.
                lv_found = abap_true.
                IF pe-ConditionRateAmount <> 0.
                  EXIT.
                ENDIF.
              ENDIF.
            ENDLOOP.
            IF lv_found = abap_true.
              IF abs( pe_use-ConditionRateAmount ) <> lv_amt.
                APPEND VALUE #( %tky                         = pe_use-%tky
                                ConditionRateAmount          = lv_amt
                                %control-ConditionRateAmount = if_abap_behv=>mk-on ) TO price_upd.
              ENDIF.
            ELSE.
              " no condition line of that type yet -> create it on the existing item
              APPEND VALUE #( %tky    = si-%tky
                              %target = VALUE #( ( %cid                = |P_{ si-SalesOrderItem }_{ lv_ctype }|
                                                   ConditionType       = lv_ctype
                                                   ConditionRateAmount = lv_amt
                                                   ConditionCurrency   = lv_curr ) ) ) TO new_prices.
            ENDIF.
          ENDDO.
        ELSE.
          " quantity 0, or a second SO item for the same SKU
          APPEND VALUE #( %tky = si-%tky
                          SalesDocumentRjcnReason = c_reject_reason
                          %control-SalesDocumentRjcnReason = if_abap_behv=>mk-on ) TO updates.
        ENDIF.
        first = abap_false.
      ENDLOOP.
      IF first = abap_true AND t-qty > 0.     " SKU not on the SO yet
        APPEND t TO additions.
      ENDIF.
    ENDLOOP.

    " Complete list: open SO items that belong to no SKU of the order -> reject
    IF full = abap_true.
      LOOP AT so_items INTO DATA(rest) WHERE SalesDocumentRjcnReason IS INITIAL.
        IF NOT line_exists( claimed[ table_line = CONV string( rest-SalesOrderItem ) ] ).
          APPEND VALUE #( %tky = rest-%tky
                          SalesDocumentRjcnReason = c_reject_reason
                          %control-SalesDocumentRjcnReason = if_abap_behv=>mk-on ) TO updates.
        ENDIF.
      ENDLOOP.
    ENDIF.

    IF updates IS INITIAL AND additions IS INITIAL AND price_upd IS INITIAL AND new_prices IS INITIAL.
      r = VALUE #( sales_order = sales_order status = c_status-skipped
                   message = |No item change against sales order { sales_order }| ).
      RETURN.
    ENDIF.

    " New items: one per SKU, with the SKU as customer material; ZSEL / ZDIS only if sent
    DATA new_items  TYPE TABLE FOR CREATE i_salesordertp\\SalesOrder\_Item.
    DATA lv_n       TYPE i.
    IF additions IS NOT INITIAL.
      APPEND VALUE #( SalesOrder = lv_vbeln ) TO new_items ASSIGNING FIELD-SYMBOL(<ni>).
      LOOP AT additions INTO DATA(a).
        lv_n = lv_n + 1.
        DATA(lv_cid) = |ADD_{ lv_n }|.
        APPEND VALUE #( %cid               = lv_cid
                        Product            = a-product
                        RequestedQuantity  = a-qty
                        Plant              = a-plant
                        MaterialByCustomer = a-sku ) TO <ni>-%target.
        IF a-price <> 0 OR a-discount <> 0.
          APPEND VALUE #( %cid_ref = lv_cid ) TO new_prices ASSIGNING FIELD-SYMBOL(<np>).
          IF a-price <> 0.
            APPEND VALUE #( %cid                = |{ lv_cid }_SEL|
                            ConditionType       = c_cond_sel
                            ConditionRateAmount = a-price
                            ConditionCurrency   = lv_curr ) TO <np>-%target.
          ENDIF.
          IF a-discount <> 0.
            APPEND VALUE #( %cid                = |{ lv_cid }_DIS|
                            ConditionType       = c_cond_dis
                            ConditionRateAmount = a-discount
                            ConditionCurrency   = lv_curr ) TO <np>-%target.
          ENDIF.
        ELSE.
          lv_noprc = lv_noprc + 1.
        ENDIF.
      ENDLOOP.
    ENDIF.

    " [EDIT-V2b] Order matters: EML runs the operations in the order written, and a %cid_ref
    " can only point to an instance created BEFORE it. So: 1) create the new items (%cid ADD_n),
    " 2) update existing items, 3) create the price elements of the new items (%cid_ref ADD_n).
    " (Before: prices came first and pointed to items that did not exist yet -> short dump.)
    MODIFY ENTITIES OF i_salesordertp
      ENTITY SalesOrder
        CREATE BY \_Item
          FIELDS ( Product RequestedQuantity Plant MaterialByCustomer ) WITH new_items
      ENTITY SalesOrderItem
        UPDATE FROM updates
        CREATE BY \_ItemPricingElement
          FIELDS ( ConditionType ConditionRateAmount ConditionCurrency ) WITH new_prices
      " [EDIT-V2c][CHECK] same alias as in DATA price_upd
      ENTITY SalesOrderItemPricingElement
        UPDATE FROM price_upd
      FAILED DATA(failed_so)
      REPORTED DATA(reported_so).
    IF failed_so IS NOT INITIAL.
      r = VALUE #( sales_order = sales_order status = c_status-error
                   message = so_error_text( reported = reported_so
                                            fallback = |Change of sales order { sales_order } failed| ) ).
    ELSE.
      r = VALUE #( sales_order = sales_order status = c_status-success
                   message = |SO { sales_order } changed: { lines( updates ) } item(s) updated/rejected, { lines( additions ) } added, | &&
                             |{ lines( price_upd ) + lines( new_prices ) } price/discount line(s) set| &&
                             COND string( WHEN lv_noprc > 0 THEN | ({ lv_noprc } without price: SAP pricing)| ) ).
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

  METHOD updateOrder.
    " [UPDATE-API] POST .../ShopifyOrder/SAP__self.updateOrder
    "   { "ShopifyOrderId": "6930302926907", "CustDefName": "...", "BillingCity": "...", ... }
    " Changes the latest CreateOrder message of the ID in place (no UpdateOrder record).
    " Order of work: 1) sales order (API_SALES_ORDER_SRV saves at once), 2) table rows (saver).
    " The table only gets what SAP accepted, so both stay the same.
    TYPES: BEGIN OF ty_fld,
             name    TYPE string,
             partner TYPE string,      " SP = sold-to, BP = bill-to, ALL = both (e-mail)
           END OF ty_fld.
    DATA lt_fld  TYPE STANDARD TABLE OF ty_fld WITH EMPTY KEY.
    DATA lv_id   TYPE zshopify_order-id.
    DATA lv_so   TYPE zshopify_order-sales_order.
    DATA lv_err  TYPE string.
    DATA lv_msg  TYPE string.
    DATA lt_pf   TYPE string_table.
    DATA lt_done TYPE string_table.
    DATA lt_chg  TYPE STANDARD TABLE OF ty_fld WITH EMPTY KEY.
    DATA upd     TYPE TABLE FOR UPDATE zi_shopify_hdr_mapping\\ShopifyOrder.
    DATA ls_view TYPE zi_shopify_hdr_mapping.

    lt_fld = VALUE #( partner = `SP`
                      ( name = `CUSTDEFNAME` )         ( name = `CUSTDEFADDRESS1` )
                      ( name = `CUSTDEFCITY` )         ( name = `CUSTDEFZIP` )
                      ( name = `CUSTDEFPHONE` )        ( name = `CUSTDEFPROVINCECODE` )
                      ( name = `CUSTDEFCOUNTRYCODE` )  ( name = `CUSTOMERPHONE` )
                      partner = `BP`
                      ( name = `BILLINGNAME` )         ( name = `BILLINGADDRESS1` )
                      ( name = `BILLINGCITY` )         ( name = `BILLINGZIP` )
                      ( name = `BILLINGPHONE` )        ( name = `BILLINGPROVINCECODE` )
                      ( name = `BILLINGCOUNTRYCODE` )
                      partner = `ALL`
                      ( name = `CUSTOMEREMAIL` ) ).

    LOOP AT keys INTO DATA(key).
      CLEAR: lv_id, lv_so, lv_err, lv_msg, lt_pf, lt_done, lt_chg, upd, ls_view.
      DATA(lv_in) = condense( CONV string( key-%param-ShopifyOrderId ) ).

      " ---- 1. Checks ------------------------------------------------------------------
      IF lv_in IS INITIAL OR NOT matches( val = lv_in pcre = `\d{1,20}` ).
        lv_err = |Invalid Shopify order ID '{ lv_in }'|.
      ELSE.
        lv_id = lv_in.                                       " numc: adds leading zeros
        SELECT * FROM zshopify_order WHERE id = @lv_id INTO TABLE @DATA(lt_all).
        IF lt_all IS INITIAL.
          lv_err = |Shopify order { lv_in } not found|.
        ELSEIF line_exists( lt_all[ method = c_method-delete ] ).
          lv_err = |Shopify order { lv_in } is deleted (DeleteOrder); it cannot be updated|.
        ELSEIF line_exists( lt_all[ method = c_method-cancel ] ).
          lv_err = |Shopify order { lv_in } is cancelled (CancelOrder); it cannot be updated|.
        ELSEIF NOT line_exists( lt_all[ method = c_method-create ] ).
          lv_err = |Shopify order { lv_in } has no CreateOrder record|.
        ENDIF.
      ENDIF.
      IF lv_err IS NOT INITIAL.
        APPEND VALUE #( %cid = key-%cid ) TO failed-shopifyorder.
        APPEND VALUE #( %cid = key-%cid
                        %msg = new_message_with_text( severity = if_abap_behv_message=>severity-error
                                                      text     = lv_err ) ) TO reported-shopifyorder.
        CONTINUE.
      ENDIF.

      " ---- 2. Latest CreateOrder message and its current header data ------------------
      SORT lt_all BY updated_date DESCENDING updated_time DESCENDING.
      DATA(ls_hdr) = lt_all[ method = c_method-create ].
      LOOP AT lt_all INTO DATA(ls_any) WHERE sales_order IS NOT INITIAL.
        lv_so = ls_any-sales_order.
        EXIT.
      ENDLOOP.
      SELECT SINGLE * FROM zi_shopify_hdr_mapping
        WHERE ShopifyOrderId = @ls_hdr-id
          AND Method         = @ls_hdr-method
          AND UpdatedDate    = @ls_hdr-updated_date
          AND UpdatedTime    = @ls_hdr-updated_time
        INTO @ls_view.
      IF sy-subrc <> 0.
        APPEND VALUE #( %cid = key-%cid ) TO failed-shopifyorder.
        APPEND VALUE #( %cid = key-%cid
                        %msg = new_message_with_text( severity = if_abap_behv_message=>severity-error
                                                      text     = |Order { lv_in }: header data not found in ZI_SHOPIFY_HDR_MAPPING (customer mapping missing?)| ) )
          TO reported-shopifyorder.
        CONTINUE.
      ENDIF.

      " ---- 3. Merge: a field counts only if it is sent (not empty) and differs ---------
      APPEND VALUE #( ShopifyOrderId = ls_hdr-id
                      Method         = ls_hdr-method
                      UpdatedDate    = ls_hdr-updated_date
                      UpdatedTime    = ls_hdr-updated_time ) TO upd ASSIGNING FIELD-SYMBOL(<u>).
      LOOP AT lt_fld INTO DATA(f).
        ASSIGN COMPONENT f-name OF STRUCTURE key-%param TO FIELD-SYMBOL(<new>).
        ASSIGN COMPONENT f-name OF STRUCTURE ls_view   TO FIELD-SYMBOL(<old>).
        IF <new> IS NOT ASSIGNED OR <old> IS NOT ASSIGNED.
          CONTINUE.
        ENDIF.
        DATA(lv_new) = condense( CONV string( <new> ) ).
        IF lv_new IS NOT INITIAL AND lv_new <> condense( CONV string( <old> ) ).
          <old> = lv_new.                                    " merged data for the API
          APPEND f TO lt_chg.
        ENDIF.
        UNASSIGN: <new>, <old>.
      ENDLOOP.

      IF lt_chg IS INITIAL.
        APPEND VALUE #( %cid = key-%cid
                        %msg = new_message_with_text( severity = if_abap_behv_message=>severity-information
                                                      text     = |Order { lv_in }: name, address and phone already as sent, nothing changed| ) )
          TO reported-shopifyorder.
        CONTINUE.
      ENDIF.

      " ---- 4. Sales order: only the partners whose data changed -------------------------
      IF lv_so IS NOT INITIAL.
        IF line_exists( lt_chg[ partner = `SP` ] ) OR line_exists( lt_chg[ partner = `ALL` ] ).
          APPEND `SP` TO lt_pf.
        ENDIF.
        IF line_exists( lt_chg[ partner = `BP` ] ) OR line_exists( lt_chg[ partner = `ALL` ] ).
          APPEND `BP` TO lt_pf.
        ENDIF.
        NEW zcl_shopify_so_api( )->update_partner_addresses(
          EXPORTING iv_sales_order = lv_so
                    is_order       = ls_view
                    it_partners    = lt_pf
          IMPORTING ev_error       = lv_err
                    et_done        = lt_done ).

        IF lv_err IS NOT INITIAL AND lt_done IS INITIAL.
          " SAP changed nothing -> table not changed either (caller may resend)
          APPEND VALUE #( %cid = key-%cid ) TO failed-shopifyorder.
          APPEND VALUE #( %cid = key-%cid
                          %msg = new_message_with_text( severity = if_abap_behv_message=>severity-error
                                                        text     = |Order { lv_in }, SO { lv_so }: { lv_err }| ) )
            TO reported-shopifyorder.
          CONTINUE.
        ENDIF.
        IF lv_err IS NOT INITIAL.
          " Sold-to saved in SAP, bill-to refused: store only what SAP has (bill-to fields stay old)
          DELETE lt_chg WHERE partner = `BP`.
        ENDIF.
      ENDIF.

      " ---- 5. Table: only the stored fields, %control on -> saver writes all rows ---------
      LOOP AT lt_chg INTO f.
        ASSIGN COMPONENT f-name OF STRUCTURE ls_view TO FIELD-SYMBOL(<val>).
        ASSIGN COMPONENT f-name OF STRUCTURE <u> TO FIELD-SYMBOL(<dst>).
        ASSIGN COMPONENT f-name OF STRUCTURE <u>-%control TO FIELD-SYMBOL(<ctl>).
        IF <val> IS ASSIGNED AND <dst> IS ASSIGNED AND <ctl> IS ASSIGNED.
          <dst> = <val>.
          <ctl> = if_abap_behv=>mk-on.
        ENDIF.
        UNASSIGN: <val>, <dst>, <ctl>.
      ENDLOOP.

      DATA(lv_when) = COND string( WHEN key-%param-UpdatedDate IS NOT INITIAL
                                   THEN | (Shopify { key-%param-UpdatedDate } { key-%param-UpdatedTime })| ).
      DATA(lv_fields) = REDUCE string( INIT t = `` FOR c IN lt_chg
                                       NEXT t = COND #( WHEN t IS INITIAL THEN c-name ELSE |{ t }, { c-name }| ) ).
      IF lv_so IS INITIAL.
        lv_msg = |Updated { lines( lt_chg ) } field(s){ lv_when }; no sales order yet, it will be created with them|.
      ELSEIF lv_err IS INITIAL.
        lv_msg = |SO { lv_so }: { concat_lines_of( table = lt_pf sep = ` + ` ) } updated{ lv_when }|.
        <u>-SoStatus  = c_status-success.
        <u>-%control-SoStatus = if_abap_behv=>mk-on.
      ELSE.
        lv_msg = |SO { lv_so }: sold-to updated, bill-to NOT updated{ lv_when }: { lv_err }|.
        <u>-SoStatus  = c_status-error.
        <u>-%control-SoStatus = if_abap_behv=>mk-on.
      ENDIF.
      IF lv_so IS NOT INITIAL.
        <u>-SoMessage = lv_msg.
        <u>-%control-SoMessage = if_abap_behv=>mk-on.
      ENDIF.

      MODIFY ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE
        ENTITY ShopifyOrder
          UPDATE FROM upd
        FAILED DATA(upd_failed).
      IF upd_failed IS NOT INITIAL.
        APPEND VALUE #( %cid = key-%cid ) TO failed-shopifyorder.
        APPEND VALUE #( %cid = key-%cid
                        %msg = new_message_with_text( severity = if_abap_behv_message=>severity-error
                                                      text     = |Order { lv_in }: table could not be updated ({ lv_msg })| ) )
          TO reported-shopifyorder.
        CONTINUE.
      ENDIF.

      APPEND VALUE #( %cid = key-%cid
                      %msg = new_message_with_text(
                               severity = COND #( WHEN lv_err IS NOT INITIAL
                                                  THEN if_abap_behv_message=>severity-warning
                                                  ELSE if_abap_behv_message=>severity-success )
                               text     = |Order { lv_in }: { lv_msg }. Fields: { lv_fields }| ) )
        TO reported-shopifyorder.
    ENDLOOP.
  ENDMETHOD.

  METHOD editOrder.
    " [EDIT-V2] Edits the SAME CreateOrder message (no EditOrder record) and its sales order.
    " Body (CPI maps Shopify's order_edit webhook to this):
    "   { "ShopifyOrderId": "6930307383355",        <- order_edit.order_id
    "     "EditId":         "176576987195",         <- order_edit.id (duplicate protection)
    "     "_Items": [ { "LineItemId": "19036119695419", "Delta": 1,     <- additions: +delta
    "                   "Sku": "...", "Price": 0, "Discount": 0 } ] }   <- removals:  -delta
    " Per item:
    "   LineItemId sent : line found by Shopify line item id, new quantity = old + Delta.
    "                     Id not in the order yet = new line; then Sku is required (Price optional).
    "   no LineItemId   : old format, Sku + Quantity = new total quantity.
    TYPES tt_db TYPE STANDARD TABLE OF zshopify_order WITH EMPTY KEY.
    DATA lv_id     TYPE zshopify_order-id.
    DATA lv_edit   TYPE zshopify_edt_log-edit_id.
    DATA lv_line   TYPE zshopify_order-line_item_id.
    DATA lv_so     TYPE zshopify_order-sales_order.
    DATA lv_max    TYPE zshopify_order-line_item_id.
    DATA lv_error  TYPE string.
    DATA lt_db     TYPE tt_db.        " rows to write (changed + new)
    DATA lt_view   TYPE STANDARD TABLE OF zi_shopify_item_mapping WITH EMPTY KEY.
    DATA lt_tgt    TYPE tt_items.     " complete target state for the sales order
    DATA ls_row    TYPE zshopify_order.
    DATA lv_matnr  TYPE zdb_matl_map-sap_matnr.
    DATA lv_first  TYPE abap_bool.
    DATA lv_chg    TYPE abap_bool.
    DATA lv_plant  TYPE zi_shopify_item_mapping-Plant.
    DATA lv_qty    TYPE zshopify_order-line_item_quantity.
    DATA lv_newqty TYPE i.
    DATA lv_sku    TYPE zshopify_order-sku.
    DATA lv_msg    TYPE string.
    DATA lv_done   TYPE abap_bool.
    DATA outcome   TYPE ty_outcome.

    LOOP AT keys INTO DATA(key).
      CLEAR: lv_id, lv_edit, lv_so, lv_max, lv_error, lt_db, lt_view, lt_tgt, outcome, lv_plant, lv_msg.
      DATA(lv_in) = condense( CONV string( key-%param-ShopifyOrderId ) ).
      lv_edit     = condense( CONV string( key-%param-EditId ) ).

      " ---- 1. Checks ------------------------------------------------------------------
      IF lv_in IS INITIAL OR NOT matches( val = lv_in pcre = `\d{1,20}` ).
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
        ELSEIF line_exists( lt_all[ method = c_method-cancel ] ).
          lv_error = |Shopify order { lv_in } is cancelled (CancelOrder); it cannot be edited|.
        ELSEIF NOT line_exists( lt_all[ method = c_method-create ] ).
          lv_error = |Shopify order { lv_in } has no CreateOrder record|.
        ELSE.
          LOOP AT key-%param-_items INTO DATA(chk).
            IF chk-LineItemId IS NOT INITIAL.
              " delta format
              IF NOT matches( val = condense( CONV string( chk-LineItemId ) ) pcre = `\d{1,20}` ).
                lv_error = |Invalid LineItemId '{ chk-LineItemId }'|.
              ELSEIF chk-Delta = 0.
                lv_error = |LineItemId { chk-LineItemId }: Delta is 0 or missing|.
              ELSEIF REDUCE i( INIT n = 0 FOR x IN key-%param-_items
                               WHERE ( LineItemId = chk-LineItemId ) NEXT n = n + 1 ) > 1.
                lv_error = |LineItemId { chk-LineItemId } is sent twice; send one Delta per line|.
              ENDIF.
            ELSE.
              " old format
              IF chk-Sku IS INITIAL OR chk-Quantity < 0.
                lv_error = `Every item needs LineItemId + Delta, or Sku + Quantity (0 or more)`.
              ELSEIF REDUCE i( INIT n = 0 FOR x IN key-%param-_items
                               WHERE ( Sku = chk-Sku AND LineItemId IS INITIAL ) NEXT n = n + 1 ) > 1.
                lv_error = |SKU { chk-Sku } is sent twice; send it once with the total quantity|.
              ENDIF.
            ENDIF.
            IF lv_error IS NOT INITIAL.
              EXIT.
            ENDIF.
          ENDLOOP.
        ENDIF.
      ENDIF.

      " ---- 1b. Same Shopify edit already processed? -> nothing to do (webhook sent twice)
      IF lv_error IS INITIAL AND lv_edit IS NOT INITIAL.
        CLEAR lv_done.
        SELECT SINGLE @abap_true FROM zshopify_edt_log
          WHERE edit_id = @lv_edit
          INTO @lv_done.
        IF lv_done = abap_true OR line_exists( lcl_edit_buffer=>gt_log[ edit_id = lv_edit ] ).
          APPEND VALUE #( %cid = key-%cid
                          %msg = new_message_with_text( severity = if_abap_behv_message=>severity-information
                                                        text     = |Order { lv_in }: edit { lv_edit } was already processed, ignored| ) )
            TO reported-shopifyorder.
          CONTINUE.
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
          CLEAR: lv_line, lv_sku.
          IF it-LineItemId IS NOT INITIAL.
            lv_line = condense( CONV string( it-LineItemId ) ).
          ENDIF.

          IF lv_line IS NOT INITIAL AND line_exists( lt_msg[ line_item_id = lv_line ] ).
            " ---- a) Known Shopify line: old quantity + Delta
            ASSIGN lt_msg[ line_item_id = lv_line ] TO FIELD-SYMBOL(<l>).
            lv_newqty = <l>-line_item_quantity + it-Delta.
            IF lv_newqty < 0.
              lv_error = |Line { lv_line } (SKU { <l>-sku }): quantity { <l>-line_item_quantity } { it-Delta } would be below 0|.
              EXIT.
            ENDIF.
            <l>-line_item_quantity        = lv_newqty.
            <l>-line_item_fulfillable_qty = lv_newqty.
            IF it-Price <> 0.
              <l>-current_total_price = it-Price.
            ENDIF.
            IF it-Discount <> 0.
              <l>-current_total_discounts = it-Discount.
            ENDIF.
            APPEND <l> TO lt_db.
            ASSIGN lt_tgt[ Uuid = <l>-uuid ] TO FIELD-SYMBOL(<tl>).
            IF sy-subrc = 0.
              <tl>-LineItemQuantity      = <l>-line_item_quantity.
              <tl>-CurrentTotalPrice     = <l>-current_total_price.
              <tl>-CurrentTotalDiscounts = <l>-current_total_discounts.
            ENDIF.

          ELSEIF lv_line IS INITIAL AND line_exists( lt_msg[ sku = it-Sku ] ).
            " ---- b) Old format, known SKU: first line gets the new total, further lines -> 0
            lv_first = abap_true.
            LOOP AT lt_msg ASSIGNING FIELD-SYMBOL(<r>) WHERE sku = it-Sku.
              lv_qty = COND #( WHEN lv_first = abap_true THEN it-Quantity ELSE 0 ).
              lv_chg = xsdbool( <r>-line_item_quantity <> lv_qty ).
              <r>-line_item_quantity        = lv_qty.
              <r>-line_item_fulfillable_qty = lv_qty.
              IF lv_first = abap_true AND it-Price <> 0
                 AND CONV decfloat34( <r>-current_total_price ) <> it-Price.
                <r>-current_total_price = it-Price.
                lv_chg = abap_true.
              ENDIF.
              IF lv_first = abap_true AND it-Discount <> 0
                 AND CONV decfloat34( <r>-current_total_discounts ) <> it-Discount.
                <r>-current_total_discounts = it-Discount.
                lv_chg = abap_true.
              ENDIF.
              lv_first = abap_false.
              IF lv_chg = abap_true.
                APPEND <r> TO lt_db.
                ASSIGN lt_tgt[ Uuid = <r>-uuid ] TO FIELD-SYMBOL(<t>).
                IF sy-subrc = 0.
                  <t>-LineItemQuantity      = <r>-line_item_quantity.
                  <t>-CurrentTotalPrice     = <r>-current_total_price.
                  <t>-CurrentTotalDiscounts = <r>-current_total_discounts.
                ENDIF.
              ENDIF.
            ENDLOOP.

          ELSE.
            " ---- c) New line (unknown line id, or unknown SKU in the old format)
            lv_qty = COND #( WHEN lv_line IS NOT INITIAL THEN it-Delta ELSE it-Quantity ).
            IF lv_qty <= 0.
              IF lv_line IS NOT INITIAL.
                lv_error = |Line { lv_line } is not in order { lv_in }, so Delta { it-Delta } cannot be applied|.
                EXIT.
              ENDIF.
              CONTINUE.                                         " old format: new SKU with 0
            ENDIF.
            IF it-Sku IS INITIAL.
              lv_error = |Line { lv_line } is new in order { lv_in }: CPI must send its Sku (and Price)|.
              EXIT.
            ENDIF.
            lv_sku = it-Sku.
            CLEAR lv_matnr.
            SELECT SINGLE sap_matnr FROM zdb_matl_map
              WHERE channel = 'SHOPIFY' AND channel_matnr = @lv_sku
              INTO @lv_matnr.
            IF lv_matnr IS INITIAL.
              lv_error = |No material mapping (zdb_matl_map) for SKU { lv_sku }|.
              EXIT.
            ENDIF.
            ls_row = lt_msg[ 1 ].                               " order/customer/address data
            TRY.
                ls_row-uuid = cl_system_uuid=>create_uuid_x16_static( ).
              CATCH cx_uuid_error.
                lv_error = `UUID could not be created`.
                EXIT.
            ENDTRY.
            IF lv_line IS NOT INITIAL.
              ls_row-line_item_id = lv_line.                    " real Shopify line item id
            ELSE.
              lv_max = lv_max + 1.
              ls_row-line_item_id = lv_max.                     " old format: no Shopify id known
            ENDIF.
            ls_row-sku                       = lv_sku.
            ls_row-line_item_quantity        = lv_qty.
            ls_row-line_item_fulfillable_qty = lv_qty.
            CLEAR ls_row-product_id.
            " Optional price / discount -> ZSEL / ZDIS on the new SO item; not sent -> SAP pricing
            ls_row-current_total_price       = it-Price.
            ls_row-current_total_discounts   = it-Discount.
            APPEND ls_row TO lt_db.
            APPEND ls_row TO lt_msg.
            APPEND VALUE #( Uuid                  = ls_row-uuid
                            ShopifyOrderId        = ls_row-id
                            LineItemId            = ls_row-line_item_id
                            Sku                   = lv_sku
                            Product               = lv_matnr
                            Plant                 = lv_plant
                            LineItemQuantity      = lv_qty
                            CurrentTotalPrice     = ls_row-current_total_price
                            CurrentTotalDiscounts = ls_row-current_total_discounts ) TO lt_tgt.
          ENDIF.
        ENDLOOP.
      ENDIF.

      IF lv_error IS NOT INITIAL.
        APPEND VALUE #( %cid = key-%cid ) TO failed-shopifyorder.
        APPEND VALUE #( %cid = key-%cid
                        %msg = new_message_with_text( severity = if_abap_behv_message=>severity-error
                                                      text     = lv_error ) ) TO reported-shopifyorder.
        CONTINUE.
      ENDIF.

      " Nothing changed in the table: still re-sync the sales order if there is one
      IF lt_db IS INITIAL AND ( lv_so IS INITIAL OR c_edit_changes_so = abap_false ).
        APPEND VALUE #( %cid = key-%cid
                        %msg = new_message_with_text( severity = if_abap_behv_message=>severity-information
                                                      text     = |Order { lv_in }: quantities already as sent, nothing changed| ) )
          TO reported-shopifyorder.
        CONTINUE.
      ENDIF.

      " ---- 4. Change the sales order - leave out by setting c_edit_changes_so = abap_false
      IF c_edit_changes_so = abap_true AND lv_so IS NOT INITIAL.
        outcome = change_so_items( sales_order = lv_so items = lt_tgt full = abap_true ).
        IF outcome-status = c_status-error.
          " SO not changed -> staging rows not changed either, edit not logged (CPI may retry)
          APPEND VALUE #( %cid = key-%cid ) TO failed-shopifyorder.
          APPEND VALUE #( %cid = key-%cid
                          %msg = new_message_with_text( severity = if_abap_behv_message=>severity-error
                                                        text     = outcome-message ) ) TO reported-shopifyorder.
          CONTINUE.
        ENDIF.
      ENDIF.

      " ---- 5. Staging rows + edit log -> saver; status/message on the CreateOrder message
      APPEND LINES OF lt_db TO lcl_edit_buffer=>gt_rows.
      IF lv_edit IS NOT INITIAL.
        APPEND VALUE #( edit_id  = lv_edit
                        order_id = lv_id
                        edited_at = utclong_current( ) ) TO lcl_edit_buffer=>gt_log.
      ENDIF.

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
    " [EDIT-V2] remember processed order_edit ids
    IF lcl_edit_buffer=>gt_log IS NOT INITIAL.
      MODIFY zshopify_edt_log FROM TABLE @lcl_edit_buffer=>gt_log.
      CLEAR lcl_edit_buffer=>gt_log.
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
    CLEAR lcl_edit_buffer=>gt_log.               " [EDIT-V2]
    CLEAR lcl_cancel_buffer=>gt_ids.
    CLEAR lcl_cancel_buffer=>gt_jobs.            " [CANCEL-BG]
    CLEAR lcl_return_buffer=>gt_jobs.            " [RETURN]
  ENDMETHOD.

ENDCLASS.


