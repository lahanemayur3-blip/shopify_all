CLASS zcl_addr_splitter DEFINITION
  PUBLIC
  FINAL
  CREATE PUBLIC .

  PUBLIC SECTION.

    INTERFACES if_oo_adt_classrun .
    TYPES: BEGIN OF ty_addr,
             street_name    TYPE c LENGTH 60,
             street_suffix1 TYPE c LENGTH 40,
             street_suffix2 TYPE c LENGTH 40,
             overflow       TYPE string,      " anything that still didn't fit
           END OF ty_addr.
 TYPES ty_limits TYPE STANDARD TABLE OF i WITH EMPTY KEY.
    CLASS-METHODS split
      IMPORTING iv_address     TYPE string
                iv_city        TYPE string OPTIONAL
      RETURNING VALUE(rs_addr) TYPE ty_addr.
  PROTECTED SECTION.
  PRIVATE SECTION.
ENDCLASS.



CLASS zcl_addr_splitter IMPLEMENTATION.


  METHOD if_oo_adt_classrun~main.
  ME->split(
    EXPORTING
      iv_address = 'B407 AMN Hansa Apartment Saraswati Baug Jogeshwari East Mumbai'
*      iv_city    =
    RECEIVING
      rs_addr    = DATA(LV_ADDRESS)
  ).

    OUT->write( LV_ADDRESS ).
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

    DATA(lt_limits) = VALUE ty_limits( ( 20 ) ( 20 ) ( 20 ) ).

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
    rs_addr-street_suffix1 = VALUE #( lt_lines[ 2 ] OPTIONAL ).
    rs_addr-street_suffix2 = VALUE #( lt_lines[ 3 ] OPTIONAL ).
    rs_addr-overflow       = lv_text.
  ENDMETHOD.
ENDCLASS.
