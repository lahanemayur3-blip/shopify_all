" =====================================================================================
" ZCL_OBD_CREATED_HANDLER (NEW) - reacts to goods issue on an outbound delivery.
" If the delivery belongs to a sales order with a CancelOrder request in zshopify_order,
" the cancel (cancel_delivery path of ZCL_SHOPIFY_ORDER_REVERSAL, via the full chain) is
" started in the background (ZCL_SHOPIFY_CANCEL_BGOP). Result -> so_status / so_message.
"
" CHECK BEFORE ACTIVATION (F2 on I_OutboundDeliveryTP -> open its behavior definition, search "event"):
"   - entity alias (here OutboundDelivery) and event name (here GIStatusChanged)
"   - the key field of the event row (here %key-OutboundDelivery)
" Replace the three names below if they differ.
"
" Loop / double run protection:
"   - acts only when goods issue is POSTED (OverallGoodsMovementStatus = C or B). The reversal
"     itself reverses goods issue (status A) and deletes the delivery -> a second event for the
"     same delivery is ignored.
"   - skips the order while its cancel is already running (so_status = W).
" =====================================================================================
" ---------------------------------------------------------------- Global Class tab ---

" ---------------------------------------------------------------- Local Types tab ----
CLASS lcl_handler DEFINITION INHERITING FROM cl_abap_behavior_event_handler.

PRIVATE SECTION.

METHODS on_gi_status_changed FOR ENTITY EVENT it_gi

FOR OutboundDelivery~GIStatusChanged.     " check entity alias / event name in the BDEF
ENDCLASS.
CLASS lcl_handler IMPLEMENTATION.

METHOD on_gi_status_changed.

DATA lv_long  TYPE zshopify_order-sales_order.

DATA lv_short TYPE zshopify_order-sales_order.

DATA lv_stat  TYPE zshopify_order-so_status.

" The handler runs asynchronously after the delivery is saved. Switch to the save phase

" so that bgPF may register the process, which the framework commits at the end.

cl_abap_tx=>save( ).

LOOP AT it_gi INTO DATA(ls_event).

DATA(lv_delivery) = ls_event-%key-OutboundDelivery.   " check key field name

" Only when goods issue is posted (C = complete, B = partial)

SELECT SINGLE FROM I_DeliveryDocument

FIELDS OverallGoodsMovementStatus

WHERE DeliveryDocument = @lv_delivery

INTO @DATA(lv_gm_status).

IF sy-subrc <> 0 OR ( lv_gm_status <> 'C' AND lv_gm_status <> 'B' ).

CONTINUE.

ENDIF.

" Sales orders of this delivery

SELECT DISTINCT ReferenceSDDocument

FROM I_DeliveryDocumentItem

WHERE DeliveryDocument            = @lv_delivery

AND ReferenceSDDocumentCategory = 'C'

INTO TABLE @DATA(lt_orders).

LOOP AT lt_orders INTO DATA(ls_order).

lv_long  = |{ ls_order-ReferenceSDDocument ALPHA = IN }|.

lv_short = condense( |{ ls_order-ReferenceSDDocument ALPHA = OUT }| ).

" Cancel request in staging? (any row of the same Shopify ID with method CancelOrder)

SELECT SINGLE FROM zshopify_order AS c

FIELDS c~id, c~so_status

WHERE c~method = 'CancelOrder'

AND c~id IN ( SELECT o~id

FROM zshopify_order AS o

WHERE o~sales_order IN ( @lv_long, @lv_short ) )

INTO @DATA(ls_cancel).

IF sy-subrc <> 0 OR ls_cancel-so_status = 'W'.

CONTINUE.          " no cancel request, or a cancel is already running

ENDIF.

DATA(lv_err) = zcl_shopify_cancel_bgop=>start( iv_id          = ls_cancel-id

iv_sales_order = lv_short ).

DATA(lv_msg) = CONV zshopify_order-so_message(

COND string( WHEN lv_err IS INITIAL

THEN |Goods issue posted on delivery { lv_delivery ALPHA = OUT }: cancel running|

ELSE |Goods issue posted, cancel could not be started: { lv_err }| ) ).

lv_stat = COND #( WHEN lv_err IS INITIAL THEN 'W' ELSE 'E' ).

UPDATE zshopify_order

SET so_status  = @lv_stat,

so_message = @lv_msg

WHERE id = @ls_cancel-id AND method = 'CancelOrder'.

ENDLOOP.

ENDLOOP.

" No COMMIT WORK here: it is not allowed in a behavior event handler. The framework

" commits when the handler ends (bgPF registration + the W status).

ENDMETHOD.
ENDCLASS.

