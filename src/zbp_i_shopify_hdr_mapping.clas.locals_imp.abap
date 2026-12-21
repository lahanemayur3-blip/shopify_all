" =====================================================================================
" ZBP_I_SHOPIFY_HDR_MAPPING  -  Local Types (complete). Replace the whole tab with this.
" Changes vs. your 19.12 backup:
"   1. get_instance_features : button also disabled when a CreateOrder already has an SO
"   2. process_create        : duplicate guard at the top (buffer + DB check)
"   3. lsc_zi_shopify_hdr_mapping (NEW, at the end): saver that writes SO / status / message
" Everything else is your code unchanged.
" =====================================================================================
CLASS lhc_shopifyorder DEFINITION INHERITING FROM cl_abap_behavior_handler.

PRIVATE SECTION.

CONSTANTS:

BEGIN OF c_method,

create TYPE c LENGTH 15 VALUE 'CreateOrder',

update TYPE c LENGTH 15 VALUE 'UpdateOrder',

edit   TYPE c LENGTH 15 VALUE 'EditOrder',

cancel TYPE c LENGTH 15 VALUE 'CancelOrder',

END OF c_method,

BEGIN OF c_status,

success TYPE c LENGTH 1 VALUE 'S',

error   TYPE c LENGTH 1 VALUE 'E',

waiting TYPE c LENGTH 1 VALUE 'W',

skipped TYPE c LENGTH 1 VALUE 'X',

END OF c_status,

c_reject_reason TYPE c LENGTH 2 VALUE '50'.   " TODO: agree the code with SD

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

METHODS process_change IMPORTING order TYPE ty_order items TYPE tt_items

RETURNING VALUE(r) TYPE ty_outcome.

METHODS process_cancel IMPORTING order TYPE ty_order

RETURNING VALUE(r) TYPE ty_outcome.

METHODS newer_change_exists IMPORTING order TYPE ty_order

RETURNING VALUE(r) TYPE abap_bool.
METHODS so_error_text IMPORTING reported TYPE data

fallback    TYPE string

RETURNING VALUE(r)    TYPE string.
ENDCLASS.
CLASS lhc_shopifyorder IMPLEMENTATION.

METHOD get_global_authorizations.

IF requested_authorizations-%action-processOrder = if_abap_behv=>mk-on.

result-%action-processOrder = if_abap_behv=>auth-allowed.

ENDIF.

ENDMETHOD.

METHOD lock.

ENDMETHOD.

METHOD get_instance_features.

READ ENTITIES OF zi_shopify_hdr_mapping IN LOCAL MODE

ENTITY ShopifyOrder FIELDS ( Method SalesOrder SoStatus ) WITH CORRESPONDING #( keys )

RESULT DATA(orders).

" Button disabled when done/skipped, or when a CreateOrder already has a sales order

result = VALUE #( FOR o IN orders

( %tky                 = o-%tky

%action-processOrder = COND #( WHEN o-SoStatus = c_status-success

OR o-SoStatus = c_status-skipped

OR ( o-Method = c_method-create AND o-SalesOrder IS NOT INITIAL )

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

WHEN c_method-update THEN process_change( order = order items = order_items )

WHEN c_method-cancel THEN process_cancel( order )

WHEN c_method-edit   THEN VALUE #( status  = c_status-skipped

message = `Edit event: applied from the next UpdateOrder message` )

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

WHERE id = @order-ShopifyOrderId AND method = @c_method-cancel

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

LOOP AT items INTO DATA(chk) WHERE Product IS INITIAL OR Plant IS INITIAL.

r = VALUE #( sales_order = order-BaseSalesOrder status = c_status-error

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

READ ENTITIES OF i_salesordertp

ENTITY SalesOrder BY \_Item

FIELDS ( Product RequestedQuantity SalesDocumentRjcnReason )

WITH VALUE #( ( SalesOrder = order-BaseSalesOrder ) )

RESULT DATA(so_items)

FAILED DATA(read_failed).

IF read_failed IS NOT INITIAL.

r = VALUE #( sales_order = order-BaseSalesOrder status = c_status-error

message = |Sales order { order-BaseSalesOrder } could not be read| ).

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

r = VALUE #( sales_order = order-BaseSalesOrder status = c_status-skipped

message = |No item change against sales order { order-BaseSalesOrder }| ).

RETURN.

ENDIF.

DATA new_items TYPE TABLE FOR CREATE i_salesordertp\\SalesOrder\_Item.

IF additions IS NOT INITIAL.

new_items = VALUE #( ( SalesOrder = order-BaseSalesOrder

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

r = VALUE #( sales_order = order-BaseSalesOrder status = c_status-error

message = so_error_text( reported = reported_so

fallback = |Change of sales order { order-BaseSalesOrder } failed| ) ).

ELSE.

r = VALUE #( sales_order = order-BaseSalesOrder status = c_status-success

message = |SO { order-BaseSalesOrder } changed: { lines( updates ) } item(s) updated/rejected, { lines( additions ) } added| ).

ENDIF.

ENDMETHOD.

METHOD process_cancel.

IF order-BaseSalesOrder IS INITIAL.

r = VALUE #( status = c_status-skipped message = `Cancelled in Shopify; no SAP sales order exists` ).

RETURN.

ENDIF.

READ ENTITIES OF i_salesordertp

ENTITY SalesOrder BY \_Item

FIELDS ( SalesDocumentRjcnReason )

WITH VALUE #( ( SalesOrder = order-BaseSalesOrder ) )

RESULT DATA(so_items)

FAILED DATA(read_failed).

IF read_failed IS NOT INITIAL.

r = VALUE #( sales_order = order-BaseSalesOrder status = c_status-error

message = |Sales order { order-BaseSalesOrder } could not be read| ).

RETURN.

ENDIF.

DATA rejects TYPE TABLE FOR UPDATE i_salesordertp\\SalesOrderItem.

rejects = VALUE #( FOR si IN so_items WHERE ( SalesDocumentRjcnReason IS INITIAL )

( %tky = si-%tky

SalesDocumentRjcnReason = c_reject_reason

%control-SalesDocumentRjcnReason = if_abap_behv=>mk-on ) ).

IF rejects IS INITIAL.

r = VALUE #( sales_order = order-BaseSalesOrder status = c_status-skipped

message = |Sales order { order-BaseSalesOrder } already fully rejected| ).

RETURN.

ENDIF.

MODIFY ENTITIES OF i_salesordertp

ENTITY SalesOrderItem UPDATE FROM rejects

FAILED DATA(failed_so)

REPORTED DATA(reported_so).

r = COND #( WHEN failed_so IS INITIAL

THEN VALUE #( sales_order = order-BaseSalesOrder status = c_status-success

message = |SO { order-BaseSalesOrder } cancelled: { lines( rejects ) } item(s) rejected ({ order-CancelReason })| )

ELSE VALUE #( sales_order = order-BaseSalesOrder status = c_status-error

message = so_error_text( reported = reported_so

fallback = |Cancel of sales order { order-BaseSalesOrder } failed| ) ) ).

ENDMETHOD.

METHOD newer_change_exists.

SELECT SINGLE @abap_true FROM zshopify_order

WHERE id     = @order-ShopifyOrderId

AND method IN ( @c_method-update, @c_method-cancel )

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
ENDCLASS.
*======================================================================================
*
*SAVER: writes what processOrder put in the buffer to zshopify_order.
**
*Required because the BDEF says "with unmanaged save".
*======================================================================================
CLASS lsc_zi_shopify_hdr_mapping DEFINITION INHERITING FROM cl_abap_behavior_saver.

PROTECTED SECTION.

METHODS save_modified REDEFINITION.
ENDCLASS.
CLASS lsc_zi_shopify_hdr_mapping IMPLEMENTATION.

METHOD save_modified.

" All lines of that order message get the same values

LOOP AT update-shopifyorder INTO DATA(upd).

IF upd-SalesOrder IS NOT INITIAL.

UPDATE zshopify_order

SET sales_order = @upd-SalesOrder,

so_status   = @upd-SoStatus,

so_message  = @upd-SoMessage

WHERE id           = @upd-ShopifyOrderId

AND method       = @upd-Method

AND updated_date = @upd-UpdatedDate

AND updated_time = @upd-UpdatedTime.

ELSE.

" Error / waiting / skipped without SO: keep any sales order already stored

UPDATE zshopify_order

SET so_status  = @upd-SoStatus,

so_message = @upd-SoMessage

WHERE id           = @upd-ShopifyOrderId

AND method       = @upd-Method

AND updated_date = @upd-UpdatedDate

AND updated_time = @upd-UpdatedTime.

ENDIF.

ENDLOOP.

ENDMETHOD.
ENDCLASS.

