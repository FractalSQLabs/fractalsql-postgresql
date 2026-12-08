/* Statements written by the model may read; they may not change FractalSQL's state. */
#ifndef FSQL_GENERATED_H
#define FSQL_GENERATED_H

/* Greater than zero while a model-written statement is being planned or run. */
extern int fsql_generated_sql_depth;

/* Raises an error when `fn` is reached from a model-written statement. */
extern void fsql_refuse_in_generated_sql(const char *fn);

#endif
