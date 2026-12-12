// ExcelJS is ~940 KB. Loading it on demand (only when someone exports a sheet)
// keeps it out of the Faculty/Admin startup download.
let excelPromise: Promise<typeof import('exceljs')> | null = null;

export const loadExcelJS = () => {
  if (!excelPromise) {
    excelPromise = import('exceljs')
      .then(m => ((m as any).default ?? m) as typeof import('exceljs'))
      .catch(err => {
        excelPromise = null; // allow a retry after a network failure
        throw err;
      });
  }
  return excelPromise;
};
