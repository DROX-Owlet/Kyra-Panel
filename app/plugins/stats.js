// Example plugin. Routes under /api are login-protected.
export default ({ app, daemon }) => {
  app.get('/api/plugins/stats', async (req, res) => {
    const s = await daemon.admin('application/servers?per_page=1');
    res.json({ totalServers: s.meta.pagination.total });
  });
};
