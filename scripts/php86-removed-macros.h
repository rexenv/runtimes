
/* Appended to main/php.h by scripts/build-php.sh for PHP 8.6 only.
 *
 * PHP 8.6 removed a batch of long-deprecated macros that third-party extensions
 * still use (pecl event 3.1.x died on XtOffsetOf, measured 30 Nov 2026). These are
 * the definitions static-php-cli's own 8.6 support restores — copied from its
 * unreleased v3 branch, src/Package/Target/php.php `installRemovedMacroCompatHeader`
 * at af35a74747b41ef093d0b81f568786c74b515a72 — each one the body PHP 8.5 had, or
 * the replacement PHP's UPGRADING.INTERNALS names. Guarded, so an extension that
 * already carries its own compat definition keeps it. Delete this file the day the
 * extensions we ship release 8.6 support.
 */
#ifndef SPC_REMOVED_MACRO_COMPAT
#define SPC_REMOVED_MACRO_COMPAT
#ifndef XtOffsetOf
# define XtOffsetOf(s_type, field) offsetof(s_type, field)
#endif
#ifndef ZVAL_IS_NULL
# define ZVAL_IS_NULL(z) (Z_TYPE_P(z) == IS_NULL)
#endif
#ifndef zval_dtor
# define zval_dtor(zvalue) zval_ptr_dtor_nogc(zvalue)
#endif
#ifndef zval_is_true
# define zval_is_true(op) zend_is_true(op)
#endif
#ifndef INI_INT
# define INI_INT(name) zend_ini_long((name), strlen(name), 0)
#endif
#ifndef INI_FLT
# define INI_FLT(name) zend_ini_double((name), strlen(name), 0)
#endif
#ifndef INI_STR
# define INI_STR(name) zend_ini_string_ex((name), strlen(name), 0, NULL)
#endif
#ifndef INI_BOOL
# define INI_BOOL(name) ((bool) INI_INT(name))
#endif
#ifndef ZEND_PARSE_PARAMS_THROW
# define ZEND_PARSE_PARAMS_THROW 0
#endif
#ifndef EMPTY_SWITCH_DEFAULT_CASE
# define EMPTY_SWITCH_DEFAULT_CASE() default: ZEND_UNREACHABLE(); break;
#endif
#ifndef zend_parse_parameters_throw
# define zend_parse_parameters_throw(num_args, ...) zend_parse_parameters(num_args, __VA_ARGS__)
#endif
#ifndef ZEND_WRONG_PARAM_COUNT
# define ZEND_WRONG_PARAM_COUNT() { zend_wrong_param_count(); return; }
#endif
#ifndef WRONG_PARAM_COUNT
# define WRONG_PARAM_COUNT ZEND_WRONG_PARAM_COUNT()
#endif
#ifndef OPENBASEDIR_CHECKPATH
# define OPENBASEDIR_CHECKPATH(filename) php_check_open_basedir(filename)
#endif
#endif
