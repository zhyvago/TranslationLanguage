#ifndef DEEP_FILTER_H
#define DEEP_FILTER_H

#include <stddef.h>

typedef struct DFState DFState;

DFState *df_create(const char *path, float atten_lim, const char *log_level);
size_t df_get_frame_length(DFState *st);
float df_process_frame(DFState *st, float *input, float *output);
void df_set_atten_lim(DFState *st, float lim_db);
void df_free(DFState *st);

#endif
